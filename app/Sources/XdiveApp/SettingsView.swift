import AVFoundation
import ScreenLookMacChrome
import XdiveClient
import XdiveCore
import XdiveRoomKit
import SwiftUI
import TrillionScreens
import UniformTypeIdentifiers

/// Centralized Grade-5 plain-English help popovers shared across all Settings panes.
/// Explanations live here in `?` popovers rather than verbose multi-line paragraphs under rows.
enum SettingsHelpCatalog {
    static let surprises = SettingHelpContent(
        id: "settings.surprises", title: "Surprises",
        summary: "When a moment starts on its own, you can play it now, save it for later, see just the text or skip it."
    )

    static let screenLook = SettingHelpContent(
        id: "settings.screen-look",
        title: "Colors",
        summary: "The colors of everything xdive shows you. They change right away."
    )

    static let agentAvatars = SettingHelpContent(
        id: "settings.agent-avatars",
        title: "Faces",
        summary: "Where your AIs get their characters from. To change one of them, right-click its cursor and choose Character."
    )

    static let inputMode = SettingHelpContent(
        id: "settings.input-mode",
        title: "How they click and type",
        items: [
            SettingHelpItem(symbol: InputMode.background.symbol, label: InputMode.background.plainLabel, detail: "Your AIs work in the background."),
            SettingHelpItem(symbol: InputMode.guide.symbol, label: InputMode.guide.plainLabel, detail: "They point, and you click."),
            SettingHelpItem(symbol: InputMode.drive.symbol, label: InputMode.drive.plainLabel, detail: "They use your real mouse and keyboard."),
        ]
    )

    static let actionSpeed = SettingHelpContent(
        id: "settings.action-speed",
        title: "How fast they work",
        summary: "Careful: they wait after every step until your screen stands still. Fast: they go straight on to the next step."
    )

    static let floatingVoiceOrb = SettingHelpContent(
        id: "settings.floating-voice-orb",
        title: "Keep the listening bar on screen",
        summary: "A small bar stays on your screen and shows whether xdive hears you, is paused or is busy. When this is off, the bar only comes while you talk."
    )

    static let showBuddy = floatingVoiceOrb

    static let showWhoJoins = SettingHelpContent(
        id: "settings.show-who-joins",
        title: "Show who joins",
        summary: "When an AI joins, a small card shows its name, its chat and its app. The bell lists them either way."
    )

    static let followCursor = SettingHelpContent(
        id: "settings.follow-cursor",
        title: "Stay near my mouse when they have nothing to do",
        summary: "AIs with nothing to do wait next to your mouse, so you don't have to look for them."
    )

    static let drawingOn = SettingHelpContent(
        id: "settings.drawing-on",
        title: "Draw on screen",
        summary: "Lets your AIs circle, point and write on your screen to show you something. One Esc takes their marks off."
    )

    static let modelSeesDrawings = SettingHelpContent(
        id: "settings.model-sees-drawings",
        title: "Let AIs see their own drawings",
        summary: "The pictures AIs get of your screen also show what they drew, so they can check that it's in the right place. Always off when they may see only one app."
    )

    static let pointerSpeed = SettingHelpContent(
        id: "settings.pointer-speed",
        title: "How fast their cursors move",
        summary: "How quickly an AI's cursor moves across your screen when it shows you something."
    )

    static let pointerStyle = SettingHelpContent(
        id: "settings.pointer-style",
        title: "How their cursors look",
        summary: "A normal cursor, or a long arm that reaches in from the edge of the screen."
    )

    static let dailyUpdates = SettingHelpContent(
        id: "settings.daily-updates",
        title: "Look for a new version every day",
        summary: "Once a day xdive looks whether there is a newer version, and tells you. Nothing is downloaded or installed until you do it."
    )

    static let confirmRisky = SettingHelpContent(
        id: "settings.confirm-risky",
        title: "Ask before risky actions",
        summary: "Asks before sending, deleting, paying, or entering a password. When off, xdive still asks before quitting an app or closing a window or tab."
    )

    static let countdown = SettingHelpContent(
        id: "settings.countdown",
        title: "Time to answer",
        summary: "How many seconds you have to say yes to a risky step. If you don't answer, it doesn't happen."
    )

    static let allowDrive = SettingHelpContent(
        id: "settings.allow-drive",
        title: "Let them take over the mouse",
        summary: "Your AIs can use your mouse and keyboard when you choose Take over. Press Esc twice to stop them."
    )

    static let pointerTolerance = SettingHelpContent(
        id: "settings.pointer-tolerance",
        title: "Take back the mouse",
        summary: "Move your mouse and the AI stops. Choose how far you have to move it. Big move is for you if your hand shakes or bumps the mouse."
    )

    static let brainConnection = SettingHelpContent(
        id: "settings.brain-connection",
        title: "Where it runs",
        summary: "xdive has a part that works in the background. It runs on this computer unless you type the address of another one here."
    )

    static let autoStartBrain = SettingHelpContent(
        id: "settings.auto-start-brain",
        title: "Start it when it isn't running",
        summary: "When xdive's background part doesn't answer, xdive starts it again on this computer."
    )

    static let apiKeys = SettingHelpContent(
        id: "settings.api-keys",
        title: "Keys from AI companies",
        summary: "A key is a long password you get from an AI company, so xdive may use its AI. Your Mac keeps it safe in your Keychain. Each key goes only to the company it came from."
    )

    static let microphone = SettingHelpContent(
        id: "settings.microphone",
        title: "Microphone",
        summary: "The microphone xdive hears you with. It's only on while you hold the keys to talk or while Live is on. If you unplug it, xdive uses the one your Mac uses."
    )

    static let speakReplies = SettingHelpContent(
        id: "settings.speak-replies",
        title: "Read answers out loud",
        summary: "You always get answers in writing. When this is on, you hear them too."
    )

    static let soundEffects = SettingHelpContent(
        id: "settings.sound-effects",
        title: "Sounds",
        summary: "A short sound when an answer, a question or a sticker comes in. Pick which sounds, add your own, and choose when they play."
    )

    static let shortcuts = SettingHelpContent(
        id: "settings.shortcuts",
        title: "Keyboard shortcuts",
        summary: "Press Esc twice at any time to stop everything. That one always stays. Keys your Mac needs itself, such as those for screenshots, can't be used here."
    )

    static var shareScope: SettingHelpContent {
        SettingHelpContent(
            id: "settings.share-scope",
            title: "What they see",
            summary: "With the whole screen, AIs can help in any window you have open. With one app they see only that app, and everything else is black."
                + (AIDesktops.areOn ? " An AI with a desktop you gave it still sees that one, and asks you before it opens another app there." : "")
        )
    }

    static let aiDesktops = SettingHelpContent(
        id: "settings.ai-desktops",
        title: "Give AIs their own desktops",
        summary: "On by default. Each AI can work on its own off-screen desktop so your screen and mouse stay yours. Turn this off anytime to keep every AI on your main screen."
    )

    static let screensInCaptures = SettingHelpContent(
        id: "settings.screens-in-captures",
        title: "Show Screens in screenshots and recordings",
        summary: "Your screenshots and recording apps can see the Screens window, including any computer previews it shows."
    )

    static let modelSeesXdive = SettingHelpContent(
        id: "settings.model-sees-xdive",
        title: "They also see xdive",
        summary: "When this is off, the pictures AIs get don't show xdive itself: no cursors, no bar and no window of xdive."
    )

    static let appNotes = SettingHelpContent(
        id: "settings.app-notes",
        title: "Notes for one app",
        summary: "Something your AIs should know in one app, such as how you sign your emails. They get it only while that app is in front. They still ask before anything risky."
    )

    static let diagnosticReport = SettingHelpContent(
        id: "settings.diagnostic-report",
        title: "Report for support",
        summary: DiagnosticReport.contents
    )

    static let allGeneral: [SettingHelpContent] = [
        screenLook, agentAvatars, inputMode, actionSpeed, showBuddy, followCursor, modelSeesDrawings, pointerStyle,
    ]
}

/// Canonical layout metrics shared across EVERY Settings tab so every toggle, segmented
/// control, picker, stepper, and button aligns to one exact right-edge vertical axis.
enum SettingsMetrics {
    static let rowHorizontalPadding: CGFloat = 16
    static let rowVerticalPadding: CGFloat = 10
    static let rowMinHeight: CGFloat = 44
    static let cardCornerRadius: CGFloat = Theme.Radius.card
    static let contentHorizontalPadding: CGFloat = 24
    static let sectionSpacing: CGFloat = 20
    /// Lists that stand under each other on a page start and end at the same edge.
    static let listWidth: CGFloat = 280
    static let sidebarMinWidth: CGFloat = 286
    static let sidebarIdealWidth: CGFloat = 288
    static let sidebarMaxWidth: CGFloat = 304
    static let sidebarIconSize: CGFloat = 22
    static let sidebarRowCornerInset: CGFloat = 4
    static let sidebarRowTrailingPadding: CGFloat = 8
    static let sidebarRowCornerRadius = Theme.Radius.concentricInner(outer: Theme.Radius.tahoeSidebar, inset: Theme.Radius.tahoeSidebarInset)
    /// Equal leading & vertical inset around the sidebar profile orb slot (`px == py == 5`).
    static let sidebarProfileRowCornerInset: CGFloat = 5
    static let windowWidth: CGFloat = 884
    static let windowMinWidth: CGFloat = 814
    static let windowHeight: CGFloat = 600
    static let heroCollapseScrollOffset: CGFloat = 76
    static let topFadeStartScrollOffset: CGFloat = 16
    static let topFadeFullScrollOffset: CGFloat = 48
    static let topFadeHeight: CGFloat = 62
}

/// Pure Back / Forward pane navigation history stack for the Settings toolbar `< >` buttons.
struct SettingsPaneHistory: Equatable {
    private(set) var entries: [SettingsView.Pane]
    private(set) var index: Int

    init(initial: SettingsView.Pane = .general) {
        self.entries = [initial]
        self.index = 0
    }

    var current: SettingsView.Pane { entries[index] }
    var canGoBack: Bool { index > 0 }
    var canGoForward: Bool { index + 1 < entries.count }

    mutating func visit(_ pane: SettingsView.Pane) {
        guard pane != current else { return }
        if index + 1 < entries.count {
            entries.removeSubrange((index + 1)...)
        }
        entries.append(pane)
        index = entries.count - 1
    }

    @discardableResult
    mutating func goBack() -> SettingsView.Pane? {
        guard canGoBack else { return nil }
        index -= 1
        return current
    }

    @discardableResult
    mutating func goForward() -> SettingsView.Pane? {
        guard canGoForward else { return nil }
        index += 1
        return current
    }
}

/// Which Settings pane is open, and the ones opened before and after it.
@MainActor
final class SettingsNavigationState: ObservableObject {
    @Published private(set) var history: SettingsPaneHistory
    @Published var harnessKindFilter: String?

    var selectedPane: SettingsView.Pane { history.current }

    init(selectedPane: SettingsView.Pane = .general, harnessKindFilter: String? = nil) {
        history = SettingsPaneHistory(initial: selectedPane)
        self.harnessKindFilter = harnessKindFilter
    }

    func open(_ pane: SettingsView.Pane) { history.visit(pane) }
    func goBack() { history.goBack() }
    func goForward() { history.goForward() }

    func navigate(to pane: SettingsView.Pane, harnessKindFilter: String? = nil) {
        open(pane)
        self.harnessKindFilter = harnessKindFilter
    }
}

/// Settings: Native macOS 26 Liquid Glass `NavigationSplitView` sidebar + unified
/// `SettingsGroupCard` / `SettingsRow` panes with pixel-exact right-edge alignment.
struct SettingsView: View {
    enum Pane: String, CaseIterable, Identifiable {
        case general = "General and colors"
        case screen = "Drawings and stickers"
        case sharing = "Share with friends"
        case history = "History"
        case profiles = "Your name, voice and face"
        case voice = "Voice"
        case harnesses = "Your AI apps"
        case models = "Who answers you, and AI keys"
        case safety = "Safety"
        case shortcuts = "Shortcuts"
        case privacy = "What AIs see and know"
        case about = "About"

        var id: String { rawValue }

        private static let addressSlugs: [Pane: String] = [
            .general: "pane-general",
            .screen: "pane-on-your-screen",
            .sharing: "pane-sharing",
            .history: "pane-history",
            .profiles: "pane-profiles",
            .voice: "pane-voice",
            .harnesses: "pane-harnesses",
            .models: "pane-models",
            .safety: "pane-safety",
            .shortcuts: "pane-shortcuts",
            .privacy: "pane-privacy",
            .about: "pane-about",
        ]

        var address: String { "screen:xdive/\(Self.addressSlugs[self]!)" }

        var iconSymbol: String {
            switch self {
            case .general: return "gearshape.fill"
            case .screen: return "scribble.variable"
            case .sharing: return "rectangle.on.rectangle"
            case .history: return "clock.arrow.circlepath"
            case .profiles: return "person.fill"
            case .voice: return "mic.fill"
            case .harnesses: return "square.stack.3d.up"
            case .models: return "cpu"
            case .safety: return "shield.fill"
            case .shortcuts: return "command"
            case .privacy: return "lock.fill"
            case .about: return "info"
            }
        }

        /// Plain-language search terms matched by the sidebar filter.
        var searchKeywords: [String] {
            switch self {
            case .general:
                return ["general", "appearance", "colors", "how your ais work", "how they click and type", "how fast they work", "action speed", "sort new chats", "auto-sort", "folders", "not sorted yet", "listening bar", "floating voice orb", "listening pill position", "idle", "stay near my mouse", "how fast their cursors move", "pointer speed", "getting to know xdive", "new version", "turn on my mac", "behavior", "screen look", "screen looks", "palette", "color", "theme", "trillion", "midnight", "dreamcut", "ocean", "forest", "sunset", "lavender", "slate", "faces", "agent avatars", "vibrant critters", "cool flat animals", "dimensional", "globs", "characters", "custom", "create your own", "pack", "notion", "geometric", "shapes", "vrm", "3d", "seed-san", "input mode", "keep mouse", "in the background", "guide", "take over", "speed", "floating", "voice orb", "orb", "pill", "buddy", "cursor", "drawing", "startup", "login", "updates", "onboarding", "show me round", "bring in another ai", "setup", "tour"]
            case .screen:
                return ["on your screen", "screen", "draw", "drawings", "drawing toolbar", "stickers", "gifs", "memes", "pictures", "paste", "notes", "marks", "layers", "canvas", "solo", "only", "hide", "show", "erase", "clear"]
            case .sharing:
                return ["sharing", "ethos", "ethös", "member", "sign in", "rooms", "display", "main screen", "pick a screen", "one window", "app", "share screen", "screen share", "viewer link", "join", "collaborate", "spoken replies", "preferred device", "phone", "watch", "cross-device continuity"]
            case .history:
                return ["history", "tasks", "runs", "log", "logs", "recent", "timing", "conversations"]
            case .profiles:
                return ["lock party & mute chimes", "lock the room", "dismiss pending", "decline the request", "not enrolled", "your voice isn't set up", "float popover", "dock popover to menu bar", "keep xdive on the screen", "put xdive back in the menu bar", "reticle", "crosshairs", "profiles", "profile", "nickname", "what xdive knows you by", "personalization", "who xdive listens to", "live listening", "speak without sound", "your own gestures", "custom gestures", "shortcuts by voice, hand and sound", "eyes and hands", "eye tracking & blinks", "voice signature", "face", "face review", "camera", "silent speech", "gestures", "biometrics", "account", "person", "triggers", "chimes", "sound", "schedules", "dnd", "do not disturb", "out of office"]
            case .voice:
                return ["read answers out loud", "speak replies", "interrupt me", "sounds", "sound effects & chimes", "quiet hours", "kokoro", "parakeet", "caramel", "ming", "agent names", "favorite call-names", "what you call your ais", "names to use first", "voice & ears stack", "ears (speech recognition)", "voice (speech engine)", "live voice engine", "audio format: live mic stream", "how xdive hears you", "how your ais sound", "when you talk live", "microphone", "speech", "whisper", "language", "tts", "spoken", "replies", "rate", "local", "transport", "adapter", "cascaded", "duplex", "nuance", "scorer", "livestream", "obs", "camera", "quiet", "sound effects", "sound cues", "sound pack", "crisp glass", "soft tactile", "retro synth", "audio cue", "chime", "voice", "hears with", "hearing", "transcription", "speaks with", "speaking", "speed", "download", "own server", "live", "interrupt"]
            case .harnesses:
                return ["another ai app", "another ai", "terminal", "several ais from one file", "custom a2a peer", "custom mcp", "custom acp", "harnessrouter (uhp)", "harnesses", "harness", "adapters", "adapter", "custom", "mcp", "acp", "uhp", "a2a", "streaming", "turn", "catalog", "pack", "import", "context", "pointers", "claude", "codex", "cursor", "antigravity", "t3", "vscode"]
            case .models:
                return ["who answers", "models", "model", "who answers you", "keys from ai companies", "can't connect", "background part", "connection & local engine", "advanced", "thinks with", "openai", "claude", "anthropic", "gemini", "ollama", "lm studio", "own server", "api key", "keychain", "brain"]
            case .safety:
                return ["safety", "before something risky", "confirmations", "time to answer", "direct control", "stop everything", "emergency stop", "small move", "big move", "your own rule", "custom rule", "confirm", "risky", "countdown", "allow drive mode", "let them take over the mouse", "esc", "stop", "pointer tolerance", "take back the mouse", "auto-approve & tool rules", "what your ais can do", "permissions", "auto", "auto-approve", "auto approve", "ask", "off", "spend", "purchase", "buy", "app"]
            case .shortcuts:
                return ["shortcuts", "hold to talk", "box to type in", "keys", "hotkey", "push to talk", "command box", "stop"]
            case .privacy:
                return ["system & app protection override", "click and type for you", "privacy", "private mode", "see your screen", "screen", "memory", "notes", "permissions", "accessibility", "recording", "camera", "camera permission"]
            case .about:
                return ["something goes wrong", "diagnostics", "model-agnostic", "works with every ai", "about", "version", "diagnostic", "report", "support", "membership"]
            }
        }

        /// Returns all panes matching `query` (case-insensitive across title and keywords).
        static func matching(_ query: String) -> [Pane] {
            let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard !trimmed.isEmpty else { return allCases }
            let tokens = trimmed.split(whereSeparator: { $0.isWhitespace }).map(String.init)
            return allCases.filter { pane in
                let haystack = ([pane.rawValue.lowercased()] + pane.searchKeywords).joined(separator: " ")
                return tokens.allSatisfy { haystack.contains($0) }
            }
        }
    }

    let state: AppState
    @StateObject private var navigation: SettingsNavigationState
    @StateObject private var capabilities = CapabilitiesSettingsStore()
    /// One controller for the sidebar and the "Your name, voice and face" pane, so both name the same person.
    @ViewState private var profiles: ProfileSetupController
    /// The panes scrolled past their large title. The toolbar shows a small one for them.
    @ViewState private var scrolledPanes: Set<Pane> = []

    init(
        state: AppState,
        initialPane: Pane = .general,
        navigation: SettingsNavigationState? = nil
    ) {
        self.state = state
        _navigation = StateObject(wrappedValue: navigation ?? SettingsNavigationState(selectedPane: initialPane))
        _profiles = ViewState(initialValue: ProfileSetupController(appState: state))
    }

    private var compactToolbarTitleView: some View {
        let isShown = scrolledPanes.contains(navigation.selectedPane)
        return Text(navigation.selectedPane.rawValue)
            .font(.system(size: 15, weight: .semibold))
            .foregroundStyle(P.ink)
            .lineLimit(1)
            .padding(.leading, 4)
            .opacity(isShown ? 1 : 0)
            .scaleEffect(isShown ? 1.0 : 0.96, anchor: .leading)
            .offset(y: isShown ? 0 : 4)
            .animation(Theme.Motion.snappy, value: isShown)
            .accessibilityHidden(!isShown)
            // It moves while a pane scrolls, never from one pane to the next. Giving it a new `id` for that would make macOS
            // build the toolbar again with every click.
            .transaction(value: navigation.selectedPane) { $0.disablesAnimations = true }
    }

    var sidebarProfileSummary: PersonProfileSummary {
        Self.sidebarProfileSummary(of: profiles, in: state)
    }

    static func sidebarProfileSummary(of profiles: ProfileSetupController, in state: AppState) -> PersonProfileSummary {
        if let live = profiles.activeProfile {
            return live
        }
        let saved = state.activeProfileName.trimmingCharacters(in: .whitespacesAndNewlines)
        let name = saved.isEmpty ? PersonProfileSummary.unnamed : saved
        return PersonProfileSummary(
            id: "human:\(name.lowercased().replacingOccurrences(of: " ", with: "-"))",
            name: name,
            actorKind: "human",
            active: false,
            voiceSamplesCount: 0,
            faceSamplesCount: 0,
            voiceSignature: .empty,
            faceRecognition: .empty,
            silentSpeech: .empty,
            customGestures: .empty,
            gestures: [],
            voiceBands: []
        )
    }

    static func harnessDisplayStatus(for item: HarnessStatus) -> (label: String, isPositive: Bool) {
        if item.socketConfigured { return ("Connected", true) }
        if item.installed { return ("Installed", true) }
        if item.definition.category == "protocol" { return ("Available", false) }
        return ("Not installed", false)
    }

    var body: some View {
        NavigationSplitView {
            SettingsSidebar(state: state, profiles: profiles, navigation: navigation)
                .restsWhileUnseen()
                .toolbar(removing: .sidebarToggle)
                .navigationSplitViewColumnWidth(
                    min: SettingsMetrics.sidebarMinWidth,
                    ideal: SettingsMetrics.sidebarIdealWidth,
                    max: SettingsMetrics.sidebarMaxWidth
                )
        } detail: {
            SettingsPaneHost(pane: navigation.selectedPane) { pane in
                detailContent(for: pane) { isScrolled in
                    if isScrolled { scrolledPanes.insert(pane) } else { scrolledPanes.remove(pane) }
                }
                .tint(P.canopy)
            }
            .ignoresSafeArea(.container, edges: .top)
        }
        .onAppear {
            capabilities.reload()
            let state = self.state
            capabilities.transport = { [weak state] payload in
                guard let state else { return [:] }
                return try await state.controlSocketSend(state.controlSocketPath, payload, 4.0)
            }
        }
        .navigationSplitViewStyle(.balanced)
        .navigationTitle("")
        .toolbarBackground(.hidden, for: .windowToolbar)
        .toolbar {
            ToolbarItemGroup(placement: .navigation) {
                // macOS draws the shared glass capsule around toolbar items, so these stay bare.
                Button(action: navigation.goBack) {
                    Image(systemName: "chevron.left")
                        .font(.system(size: 12, weight: .semibold))
                }
                .disabled(!navigation.history.canGoBack)
                .help("Back")
                .accessibilityLabel("Back")

                Button(action: navigation.goForward) {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 12, weight: .semibold))
                }
                .disabled(!navigation.history.canGoForward)
                .help("Forward")
                .accessibilityLabel("Forward")
            }

            if #available(macOS 26.0, *) {
                ToolbarItem(placement: .navigation) {
                    compactToolbarTitleView
                }
                .sharedBackgroundVisibility(.hidden)
            } else {
                ToolbarItem(placement: .navigation) {
                    compactToolbarTitleView
                }
            }
        }
        .tint(P.canopy)
        .frame(
            minWidth: SettingsMetrics.windowMinWidth,
            idealWidth: SettingsMetrics.windowWidth,
            minHeight: 520,
            idealHeight: SettingsMetrics.windowHeight
        )
    }

    func detailContent(
        for selectedPane: Pane,
        onCompactTitleChange: ((Bool) -> Void)? = nil
    ) -> some View {
        let screens = ScreenOpener()
        screens.finished("screen:xdive/pane-general") { SettingsGeneralPane(state: state, capabilities: capabilities, onCompactTitleChange: onCompactTitleChange) }
        screens.finished("screen:xdive/pane-on-your-screen") { OnYourScreenPane(state: state, onCompactTitleChange: onCompactTitleChange) }
        screens.finished("screen:xdive/pane-sharing") { LiveSurfaceShareView(state: state, onCompactTitleChange: onCompactTitleChange) }
        screens.finished("screen:xdive/pane-history") { SettingsHistoryPane(state: state, onCompactTitleChange: onCompactTitleChange) }
        screens.finished("screen:xdive/pane-profiles") {
            ProfileSetupView(state: state, controller: profiles, onCompactTitleChange: onCompactTitleChange)
        }
        screens.finished("screen:xdive/pane-voice") {
            SettingsVoicePane(state: state, capabilities: capabilities, store: state.voiceStack, models: state.speech, navigation: navigation, onCompactTitleChange: onCompactTitleChange)
        }
        screens.finished("screen:xdive/pane-harnesses") {
            SettingsHarnessesPane(
                state: state,
                navigation: navigation,
                onCompactTitleChange: onCompactTitleChange
            )
        }
        screens.finished("screen:xdive/pane-models") { SettingsModelsPane(voice: state.voiceStack, state: state, onCompactTitleChange: onCompactTitleChange) }
        screens.finished("screen:xdive/pane-safety") { SettingsSafetyPane(state: state, onCompactTitleChange: onCompactTitleChange) }
        screens.finished("screen:xdive/pane-shortcuts") { SettingsShortcutsPane(state: state, onCompactTitleChange: onCompactTitleChange) }
        screens.finished("screen:xdive/pane-privacy") {
            SettingsPrivacyPane(state: state, capabilities: capabilities, onCompactTitleChange: onCompactTitleChange)
        }
        screens.finished("screen:xdive/pane-about") { SettingsAboutPane(state: state, onCompactTitleChange: onCompactTitleChange) }
        return screens.marked(selectedPane.address)
    }
}

// MARK: - General

struct SettingsGeneralPane: View {
    /// None of the three to pick from is Preview, so without this line nothing would say why AIs only plan.
    static func whyNothingIsClicked(in mode: InputMode) -> String? {
        mode == .dryRun ? "AIs can't click or type right now. Choose \(InputMode.background.plainLabel) to let them." : nil
    }

    @ObservedWhileSeen var state: AppState
    @ObservedWhileSeen var capabilities: CapabilitiesSettingsStore
    var onCompactTitleChange: ((Bool) -> Void)? = nil
    @Environment(\.macLook) private var look
    @Environment(\.colorScheme) private var scheme

    @MainActor
    init(
        state: AppState,
        capabilities: CapabilitiesSettingsStore? = nil,
        onCompactTitleChange: ((Bool) -> Void)? = nil
    ) {
        self.state = state
        self.capabilities = capabilities ?? CapabilitiesSettingsStore()
        self.onCompactTitleChange = onCompactTitleChange
    }

    /// Display name for the program kept in `new_ais_are_sorted_by` — never a raw id such as `claude-code`.
    static func sortProgramDisplayName(_ raw: String, catalog: [HarnessDefinition] = HarnessCatalog.load()) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = trimmed.lowercased()
        if lower.isEmpty || lower == NewAISortMode.defaultOnlyProgram || lower == "claude" || lower == "cli:claude" {
            return "Claude"
        }
        if let match = catalog.first(where: { def in
            def.id.lowercased() == lower || (def.aliases?.contains { $0.lowercased() == lower } ?? false)
        }) {
            return match.name
        }
        let cleaned = lower.hasPrefix("cli:") ? String(lower.dropFirst(4)) : lower
        if let brand = ProviderBrand.resolve(cleaned), brand != .custom {
            return brand.displayName
        }
        let words = cleaned
            .split(whereSeparator: { $0 == "-" || $0 == "_" || $0.isWhitespace })
            .map { part -> String in
                let s = String(part)
                return s.prefix(1).uppercased() + s.dropFirst()
            }
        return words.isEmpty ? "Claude" : words.joined(separator: " ")
    }

    /// Under the choice. When each chat's own AI sorts, whoever chose that also hears whose chats those are.
    static func sortNote(_ mode: NewAISortMode, catalog: [HarnessDefinition] = HarnessCatalog.load()) -> String {
        let note = "The AI you choose sees a new chat's title and your folders' names and descriptions. A chat that fits nowhere waits in “Not sorted yet”."
        guard mode == .eachOwnProvider else { return note }
        let able = catalog.filter(\.canSortChats).map { sortProgramDisplayName($0.id, catalog: catalog) }
        return note + " Only \(ListFormatter.localizedString(byJoining: able)) can sort, so chats with other AIs stay where they are."
    }

    private var sortOnlyOption: (NewAISortMode, String) {
        if case .onlyProgram(let named) = capabilities.newAISortMode,
           named != NewAISortMode.defaultOnlyProgram
        {
            return (.onlyProgram(named), "\(Self.sortProgramDisplayName(named)) for all")
        }
        return (.onlyProgram(NewAISortMode.defaultOnlyProgram), "Claude for all")
    }

    private enum ActionSpeedPreset: String, CaseIterable, Hashable {
        case careful = "Careful"
        case normal = "Normal"
        case fast = "Fast"

        init(speed: Double) {
            if speed < 0.25 {
                self = .careful
            } else if speed > 0.75 {
                self = .fast
            } else {
                self = .normal
            }
        }

        var speedValue: Double {
            switch self {
            case .careful: return 0.0
            case .normal: return 0.5
            case .fast: return 1.0
            }
        }
    }

    var body: some View {
        SettingsPaneScroll(pane: .general, onCompactTitleChange: onCompactTitleChange) {
            VStack(alignment: .leading, spacing: Theme.Space.s8) {
                Text("Appearance")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(P.ink3)
                    .padding(.horizontal, Theme.Space.s4)

                SettingsGroupCard {
                    SettingsRow(title: "Theme") {
                        ScreenLookSegmentedControl(
                            selection: $state.appearanceMode,
                            options: [
                                (.system, "System"),
                                (.light, "Light"),
                                (.dark, "Dark"),
                            ],
                            accessibilityLabel: "Theme"
                        )
                        .frame(width: 216)
                    }
                }

                ScreenLookPickerRow(selection: $state.screenLookID)

                PopoverLookPickerRow()

                AvatarStylePickerRow()
            }

            SettingsSection(title: "How your AIs work") {
                if let problem = capabilities.problem {
                    NoticeLine(problem, symbol: "exclamationmark.triangle", isProblem: true, close: { capabilities.problem = nil })
                }

                sortNewChatsRow

                SettingsRow(
                    title: "How they click and type",
                    subtitle: Self.whyNothingIsClicked(in: state.mode),
                    subtitleColor: P.ink2,
                    help: SettingsHelpCatalog.inputMode
                ) {
                    ModeSegments(mode: Binding(get: { state.mode }, set: { if !state.isReplayedInput() { state.mode = $0 } }), driveAllowed: state.driveConsent)
                }

                SettingsRow(
                    title: "How fast they work",
                    help: SettingsHelpCatalog.actionSpeed
                ) {
                    ScreenLookSegmentedControl(
                        selection: Binding(
                            get: { ActionSpeedPreset(speed: state.speed) },
                            set: { state.speed = $0.speedValue }
                        ),
                        options: [
                            (.careful, "Careful"),
                            (.normal, "Normal"),
                            (.fast, "Fast"),
                        ],
                        accessibilityLabel: "How fast they work"
                    )
                    .frame(width: 216)
                }

                SettingsToggleRow(
                    title: "Keep the listening bar on screen",
                    help: SettingsHelpCatalog.floatingVoiceOrb,
                    isOn: $state.showFloatingVoiceOrb
                )

                SettingsToggleRow(
                    title: "Show who joins",
                    help: SettingsHelpCatalog.showWhoJoins,
                    isOn: $state.showsWhoJoins
                )

                SettingsToggleRow(
                    title: "Stay near my mouse when they have nothing to do",
                    help: SettingsHelpCatalog.followCursor,
                    isOn: $state.followCursor
                )

                SurprisesRow(moments: state.moments)

                SettingsRow(title: "Where the listening bar sits") {
                    ScreenLookTactileButton(title: "Put it back", variant: .secondary) { state.resetFloatingPillPosition() }
                        .disabled(!state.hasCustomFloatingPillOffset)
                        .accessibilityHint("Puts the listening bar back where it was at first.")
                }

                SettingsRow(
                    title: "How fast their cursors move",
                    help: SettingsHelpCatalog.pointerSpeed
                ) {
                    ScreenLookSegmentedControl(
                        selection: $state.cursorSpeed,
                        options: [
                            (Theme.Buddy.Speed.slow, "Slow"),
                            (Theme.Buddy.Speed.normal, "Normal"),
                            (Theme.Buddy.Speed.fast, "Fast"),
                        ],
                        accessibilityLabel: "How fast their cursors move"
                    )
                    .frame(width: 216)
                }
            }

            startupSection

            SettingsSection(title: "Getting to know xdive") {
                SettingsRow(title: "Show me round again") {
                    ScreenLookTactileButton(title: "Start", variant: .secondary) { state.showMeRound() }
                        .accessibilityHint("xdive comes out of its icon and shows you round. Your settings stay.")
                }
                BringInRow(state: state, title: "Bring in another AI")
            }

            ToursSection(tours: state.tours, start: { state.startTour($0) })
        }
    }

    private var sortNewChatsRow: some View {
        let rows = look.rows(RowLook.self)
        let only = sortOnlyOption
        return VStack(alignment: .leading, spacing: Theme.Space.s12) {
            VStack(alignment: .leading, spacing: CGFloat(rows.titleGap)) {
                Text("Sort new chats into folders")
                    .font(.system(size: CGFloat(rows.title.size), weight: rows.title.weight.value))
                    .foregroundStyle(look.colour(rows.title.colour, scheme: scheme))
                    .fixedSize(horizontal: false, vertical: true)
                Text(Self.sortNote(capabilities.newAISortMode))
                    .font(.system(size: CGFloat(rows.subtitle.size), weight: rows.subtitle.weight.value))
                    .foregroundStyle(P.ink2)
                    .fixedSize(horizontal: false, vertical: true)
            }
            ScreenLookSegmentedControl(
                selection: Binding(
                    get: { capabilities.newAISortMode },
                    set: { capabilities.setNewAISortMode($0) }
                ),
                options: [
                    (.off, "Off"),
                    (.eachOwnProvider, "Each chat's own AI"),
                    (only.0, only.1),
                ],
                accessibilityLabel: "Sort new chats into folders"
            )
            .frame(maxWidth: .infinity)
        }
        .padding(.horizontal, SettingsMetrics.rowHorizontalPadding)
        .padding(.vertical, SettingsMetrics.rowVerticalPadding)
    }

    private var startupSection: some View {
        SettingsSection(title: "Startup") {
            if state.loginItem.isAvailable {
                SettingsToggleRow(
                    title: "Open xdive when I turn on my Mac",
                    subtitle: state.launchAtLoginNote,
                    isOn: Binding(
                        get: { state.launchAtLoginEnabled },
                        set: { on in state.setLaunchAtLogin(on) }
                    )
                )
            }
            SettingsToggleRow(
                title: "Look for a new version every day",
                help: SettingsHelpCatalog.dailyUpdates,
                isOn: $state.updateDaily
            )
        }
        .refreshesWhenSeen { state.refreshLaunchAtLogin() }
    }
}

// MARK: - Safety

struct SettingsSafetyPane: View {
    @ObservedWhileSeen var state: AppState
    var onCompactTitleChange: ((Bool) -> Void)? = nil

    var body: some View {
        SettingsPaneScroll(pane: .safety, onCompactTitleChange: onCompactTitleChange) {
            SettingsSection(title: "Before something risky") {
                SettingsToggleRow(
                    title: "Ask before risky actions",
                    help: SettingsHelpCatalog.confirmRisky,
                    isOn: $state.confirmRisky
                )

                SettingsRow(
                    title: "Time to answer",
                    help: SettingsHelpCatalog.countdown
                ) {
                    SettingsStepperControl(
                        value: $state.countdown,
                        range: AppState.countdownRange,
                        valueText: "\(state.countdown) s",
                        accessibilityLabel: "Time to answer"
                    )
                }
            }

            SettingsSection(title: "When they use your mouse") {
                SettingsToggleRow(
                    title: SettingsHelpCatalog.allowDrive.title,
                    help: SettingsHelpCatalog.allowDrive,
                    isOn: Binding(get: { state.driveConsent }, set: { if !state.isReplayedInput() { state.driveConsent = $0 } })
                )

                SettingsRow(title: "Stop everything") {
                    ShortcutKeys(["Esc", "Esc"])
                }

                SettingsRow(
                    title: SettingsHelpCatalog.pointerTolerance.title,
                    help: SettingsHelpCatalog.pointerTolerance
                ) {
                    ScreenLookSegmentedControl(
                        selection: $state.pointerTolerance,
                        options: PointerTolerance.allCases.map { ($0, $0.title) },
                        accessibilityLabel: SettingsHelpCatalog.pointerTolerance.title
                    )
                    .frame(width: 216)
                }
            }

            ToolRulesSettingsSection(store: state.toolRules)
        }
    }
}

// MARK: - Your AI & Models

struct SettingsModelsPane: View {
    @ObservedWhileSeen var voice: VoiceStackStore
    @ObservedWhileSeen var state: AppState
    var onCompactTitleChange: ((Bool) -> Void)? = nil

    @ViewState private var showingAdvancedBrain = false

    var body: some View {
        SettingsPaneScroll(pane: .models, onCompactTitleChange: onCompactTitleChange) {
            ThinksWithSection(state: state, store: voice)
            APIKeysSection(state: state)
            advancedBrainSection
        }
    }

    private var advancedBrainSection: some View {
        SettingsSection(title: "If xdive can't connect") {
            SettingsRow(
                title: "xdive's background part",
                help: SettingsHelpCatalog.brainConnection
            ) {
                HStack(spacing: 8) {
                    if voice.errorMessage != AppState.noService {
                        statusDot
                        if case .unreachable = state.status {
                            ScreenLookTactileButton(title: "Try again", variant: .secondary) { state.connect() }
                        }
                    }
                    ScreenLookTactileButton(title: showingAdvancedBrain ? "Hide" : "Show", variant: .secondary) {
                        withAnimation(Theme.Motion.snappy) { showingAdvancedBrain.toggle() }
                    }
                }
            }

            if showingAdvancedBrain {
                SettingsRow(
                    title: "Where it runs",
                    subtitle: state.brainNote,
                    help: SettingsHelpCatalog.brainConnection
                ) {
                    ScreenLookTextField(placeholder: "http://127.0.0.1:8765", text: $state.brainURL, monospaced: true)
                        .frame(width: 220)
                        .accessibilityLabel("Where it runs")
                }

                SettingsToggleRow(
                    title: "Start it when it isn't running",
                    help: SettingsHelpCatalog.autoStartBrain,
                    isOn: $state.autoStartBrain
                )
            }
        }
    }

    private var statusDot: some View {
        let (text, color): (String, Color) = {
            switch state.status {
            case .connected: return ("Connected", P.landed)
            case .connecting: return ("Connecting", P.hold)
            case .unreachable: return (AppState.noService, P.cutaway)
            case .off: return ("Off", P.ink3)
            }
        }()
        return HStack(spacing: 6) {
            Circle().fill(color).frame(width: 6, height: 6)
            Text(text)
                .font(T.caption)
                .foregroundStyle(P.ink2)
                .lineLimit(1)
        }
        .fixedSize(horizontal: true, vertical: false)
    }
}

// MARK: - Privacy

struct SettingsPrivacyPane: View {
    @ObservedWhileSeen var state: AppState
    @ObservedWhileSeen var capabilities: CapabilitiesSettingsStore
    var onCompactTitleChange: ((Bool) -> Void)? = nil

    @MainActor
    init(
        state: AppState,
        capabilities: CapabilitiesSettingsStore? = nil,
        onCompactTitleChange: ((Bool) -> Void)? = nil
    ) {
        self.state = state
        self.capabilities = capabilities ?? CapabilitiesSettingsStore()
        self.onCompactTitleChange = onCompactTitleChange
    }

    @StateObject private var appNotes = AppNotesModel()
    @ObservedObject private var windowPolicy = WindowPolicyStore.shared
    /// The running apps, and what macOS allows. Empty until it has answered.
    @ViewState private var apps: [String] = []
    @ViewState private var addProtectedApp = ""
    @ViewState private var allowed: InputReadiness.Permissions?
    @ViewState private var cameraAllowed: Bool?
    @ViewState private var askingForMicrophone = false
    @ViewState private var memoryContents = MemoryStore.Contents()
    @ViewState private var showingMemoryItems = false
    @ViewState private var noteApp = ""
    @ViewState private var noteText = ""

    var body: some View {
        SettingsPaneScroll(pane: .privacy, onCompactTitleChange: onCompactTitleChange) {
            SettingsSection(title: "Your screen") {
                SettingsToggleRow(
                    title: "AIs can see your screen",
                    subtitle: state.disclosureText,
                    isOn: state.consent.accepted != nil,
                    onToggle: state.letAIsSee
                )

                if state.consent.accepted != nil {
                    SettingsRow(title: "What they see", help: SettingsHelpCatalog.shareScope) {
                        ScreenLookSegmentedControl(
                            selection: $state.captureMode,
                            options: [
                                (CaptureMode.screen, "Whole screen"),
                                (CaptureMode.app, "One app"),
                            ],
                            accessibilityLabel: "What they see"
                        )
                        .frame(width: 216)
                    }

                    if state.captureMode == .app {
                        SettingsRow(title: "App they see") {
                            ScreenLookDropdown(
                                selection: $state.privateApp,
                                options: [ScreenLookDropdownOption(value: "", label: "Pick an app")] + apps.keeping(state.privateApp).map {
                                    ScreenLookDropdownOption(value: $0, label: $0, symbol: "macwindow")
                                },
                                placeholder: "Pick an app",
                                minWidth: 160,
                                maxWidth: 224,
                                accessibilityLabel: "App they see"
                            )
                        }
                    }
                }

                SettingsToggleRow(
                    title: SettingsHelpCatalog.screensInCaptures.title,
                    help: SettingsHelpCatalog.screensInCaptures,
                    isOn: $state.showsScreensInCaptures
                )

                SettingsToggleRow(
                    title: "Give AIs their own desktops",
                    help: SettingsHelpCatalog.aiDesktops,
                    isOn: Binding(
                        get: { capabilities.aiDesktopsEnabled },
                        set: { capabilities.setAIDesktopsEnabled($0) }
                    )
                )
            }

            if let problem = capabilities.problem {
                NoticeLine(problem, symbol: "exclamationmark.triangle", isProblem: true, close: { capabilities.problem = nil })
            }

            protectedWindowsSection

            if !memoryContents.isEmpty { savedMemory }
            appNotesSection

            SettingsSection(title: "Permissions") {
                permissionRow("Screen Recording", allowed?.screenRecordingWorks) {
                    PermissionsModel.open("Privacy_ScreenCapture")
                }
                permissionRow(
                    "Click and type for you",
                    allowed?.accessibility,
                    subtitle: allowed.flatMap { InputReadiness.staleGrantNote($0) } ?? "This lets xdive click and type in other apps."
                ) {
                    PermissionsModel.open("Privacy_Accessibility")
                }
                permissionRow(
                    "Microphone",
                    allowed.map { $0.microphone == .allowed },
                    button: allowed?.microphone == .notAsked ? "Allow" : "Open"
                ) {
                    askingForMicrophone = true
                    Task {
                        await MicrophonePermission().resolve { PermissionsModel.open("Privacy_Microphone") }
                        askingForMicrophone = false
                        await askMacOS()
                    }
                }
                .disabled(askingForMicrophone)
                permissionRow(
                    "Camera",
                    cameraAllowed
                ) {
                    PermissionsModel.open("Privacy_Camera")
                }
            }
        }
        .onAppear {
            capabilities.reload()
            memoryContents = state.memory.load()
        }
        .refreshesWhenSeen(askMacOS)
    }

    private var protectedWindowsSection: some View {
        SettingsSection(title: "Protected apps & windows") {
            ForEach(windowPolicy.document.rules) { rule in
                SettingsRow(
                    title: rule.label.isEmpty ? rule.id : rule.label,
                    subtitle: "For " + (["*": "every AI and every friend", "owner_ai": "your own AIs", "guest": "friends you share with"][rule.actorScope] ?? rule.actorScope)
                ) {
                    HStack(spacing: Theme.Space.s8) {
                        ScreenLookDropdown(
                            selection: Binding(
                                get: { rule.see.rawValue },
                                set: { next in
                                    var updated = rule
                                    updated.see = WindowSeePolicy(rawValue: next) ?? .allow
                                    windowPolicy.upsert(updated)
                                    if updated.id == "owner-ai-xdive" {
                                        state.letModelSeeXdive = updated.see == .allow
                                    }
                                }
                            ),
                            options: [
                                ScreenLookDropdownOption(value: "allow", label: "See: Allowed"),
                                ScreenLookDropdownOption(value: "hide", label: "See: Hidden"),
                            ],
                            minWidth: 140,
                            maxWidth: 140,
                            accessibilityLabel: "Visibility for \(rule.label)"
                        )
                        ScreenLookDropdown(
                            selection: Binding(
                                get: { rule.act.rawValue },
                                set: { next in
                                    var updated = rule
                                    updated.act = WindowActPolicy(rawValue: next) ?? .allow
                                    windowPolicy.upsert(updated)
                                }
                            ),
                            options: [
                                ScreenLookDropdownOption(value: "allow", label: "Click: Allowed"),
                                ScreenLookDropdownOption(value: "ask", label: "Click: Ask"),
                                ScreenLookDropdownOption(value: "block", label: "Click: Blocked"),
                            ],
                            minWidth: 144,
                            maxWidth: 144,
                            accessibilityLabel: "Input policy for \(rule.label)"
                        )
                        ScreenLookTactileButton(symbol: "trash", variant: .subtle, accessibilityLabelText: "Remove \(rule.label)") {
                            windowPolicy.remove(id: rule.id)
                        }
                    }
                }
            }

            SettingsRow(title: "Add an app to this list", subtitle: "AIs and friends won't see it or click in it") {
                HStack(spacing: Theme.Space.s8) {
                    ScreenLookDropdown(
                        selection: $addProtectedApp,
                        options: [ScreenLookDropdownOption(value: "", label: "Pick an app")] + apps.keeping(addProtectedApp).map {
                            ScreenLookDropdownOption(value: $0, label: $0, symbol: "macwindow")
                        },
                        placeholder: "Pick an app",
                        minWidth: 150,
                        maxWidth: 200,
                        accessibilityLabel: "App to add"
                    )
                    ScreenLookTactileButton(title: "Add", variant: .subtle) {
                        let name = addProtectedApp.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard !name.isEmpty else { return }
                        let slug = name.lowercased().replacingOccurrences(of: " ", with: "-")
                        let bid = NSWorkspace.shared.runningApplications.first { $0.localizedName == name }?.bundleIdentifier
                        windowPolicy.upsert(WindowPolicyRule(
                            id: "app-\(slug)",
                            label: name,
                            match: WindowPolicyMatch(bundleID: bid, app: name),
                            actorScope: "*",
                            see: .hide,
                            act: .block
                        ))
                        addProtectedApp = ""
                    }
                    .disabled(addProtectedApp.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    ScreenLookTactileButton(title: "Reset", variant: .subtle) {
                        windowPolicy.reset()
                    }
                }
            }
        }
    }

    /// The answers take 50 ms and more, so nobody waits for them while the pane draws, nor on the main thread.
    private func askMacOS() async {
        async let running = RunningApps.names()
        let read = state.readPermissions
        var (now, camera) = await Task.detached {
            (read(), AVCaptureDevice.authorizationStatus(for: .video) == .authorized)
        }.value
        now.screenFramesSeen = InputReadiness.framesSeen(lastFrame: state.session?.lastScreenFrameAt)
        (allowed, cameraAllowed) = (now, camera)
        apps = await running
    }

    private func permissionRow(
        _ name: String,
        _ ok: Bool?,
        subtitle: String? = nil,
        button: String = "Open",
        action: @escaping () -> Void
    ) -> some View {
        SettingsRow(title: name, subtitle: subtitle) {
            HStack(spacing: 8) {
                if let ok {
                    Circle()
                        .fill(ok ? P.landed : P.ink3.opacity(0.4))
                        .frame(width: 6, height: 6)
                        .accessibilityHidden(true)
                    Text(ok ? "Allowed" : "Not allowed")
                        .font(T.caption)
                        .foregroundStyle(ok ? P.ink2 : P.ink3)
                }
                ScreenLookTactileButton(title: button, variant: .secondary, action: action)
            }
        }
    }

    // MARK: Memory & App Notes

    private var savedMemory: some View {
        SettingsGroupCard {
            SettingsRow(title: "Saved on this Mac") {
                HStack(spacing: ScreenLookControlMetrics.gap) {
                    ScreenLookTactileButton(title: showingMemoryItems ? "Hide memory" : "View memory", variant: .secondary) {
                        withAnimation(Theme.Motion.snappy) { showingMemoryItems.toggle() }
                    }
                    ScreenLookTactileButton(title: "Clear memory", variant: .destructive) {
                        state.clearMemory()
                        memoryContents = state.memory.load()
                        showingMemoryItems = false
                    }
                }
            }
            if showingMemoryItems {
                let lines = memoryContents.preferences.map { "You like: \($0.text)" }
                    + memoryContents.tasks.map { "You asked for: \($0.text)" } + [memoryContents.memory].compactMap { $0 }
                Text(lines.joined(separator: "\n"))
                    .font(T.callout)
                    .foregroundStyle(P.ink2)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, SettingsMetrics.rowHorizontalPadding)
                    .padding(.bottom, SettingsMetrics.rowVerticalPadding)
            }
        }
    }

    /// Per-app notes (#143): the brain keeps them and sends an app's notes
    /// only while that app is the one xdive works in or the one in front.
    private var appNotesSection: some View {
        SettingsSection(title: "Notes for one app") {
            SettingsRow(
                title: "App",
                help: SettingsHelpCatalog.appNotes
            ) {
                ScreenLookDropdown(
                    selection: $noteApp,
                    options: [ScreenLookDropdownOption(value: "", label: "Choose an open app")] + apps.keeping(noteApp).map {
                        ScreenLookDropdownOption(value: $0, label: $0, symbol: "macwindow")
                    },
                    placeholder: "Choose an open app",
                    minWidth: 168,
                    maxWidth: 224,
                    accessibilityLabel: "App"
                )
            }

            ForEach(appNotes.answer.appNames, id: \.self) { app in
                SettingsRow(
                    title: app,
                    subtitle: (appNotes.answer.apps[app] ?? []).joined(separator: " · ")
                ) {
                    ScreenLookTactileButton(title: "Remove", variant: .destructive) { remove(app) }
                        .disabledWhen(appNotes.working)
                }
            }

            SettingsRow(title: "New note") {
                HStack(spacing: 8) {
                    ScreenLookTextField(placeholder: "One line, up to 200 characters", text: $noteText)
                        .frame(minWidth: 96, maxWidth: 210)
                        .accessibilityLabel("New note")
                    ScreenLookTactileButton(title: "Add note", variant: .secondary) {
                        appNotes.add(app: noteApp, note: noteText) { ok in if ok { noteText = "" } }
                    }
                    .disabled(appNotes.working || noteApp.isEmpty || noteText.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
            if appNotes.error == AppNotesModel.unreachable {
                SettingsRow(title: AppNotesModel.unreachable) {
                    ScreenLookTactileButton(title: "Try again", variant: .secondary) {
                        if state.servesOnly || !state.disclosureAccepted {
                            state.serveOnly()
                            if state.answersAlone { appNotes.refresh() }
                        } else {
                            state.connect()
                        }
                    }
                    .disabled(state.status == .connecting || appNotes.working)
                }
            } else if let err = appNotes.error, !err.isEmpty {
                SettingsRow(title: err) { EmptyView() }
            }
        }
        .onAppear { appNotes.refresh() }
        .onChange(of: state.letsAIsIn) { _, ready in
            if ready && appNotes.error == AppNotesModel.unreachable { appNotes.refresh() }
        }
    }

    private func remove(_ app: String) {
        let words = BigQuestionWords("Remove every note for \(app)?", text: "You can't get them back.", press: "Remove", later: "Keep them", takesAway: true)
        Task { if await BigQuestionWindow.ask(words, over: NSApp.keyWindow, thing: { BigQuestionThing.icon(RunningApps.icon(of: app)) }).answer == .press { appNotes.remove(app: app) } }
    }
}

// MARK: - Shortcuts

struct SettingsShortcutsPane: View {
    @ObservedWhileSeen var state: AppState
    var onCompactTitleChange: ((Bool) -> Void)? = nil

    var body: some View {
        SettingsPaneScroll(pane: .shortcuts, onCompactTitleChange: onCompactTitleChange) {
            SettingsSection(title: "Keyboard shortcuts") {
                SettingsRow(
                    title: "Hold to talk",
                    help: SettingsHelpCatalog.shortcuts
                ) {
                    ShortcutRecorder(
                        spokenName: "Hold to talk",
                        current: state.companion.talk,
                        others: [state.companion.stop, state.companion.open],
                        clearable: false
                    ) { s in
                        if let s { state.companion.talk = s }
                    }
                }

                SettingsRow(
                    title: "Open the box to type in",
                    subtitle: state.openShortcutNote,
                    subtitleColor: P.cutaway
                ) {
                    ShortcutRecorder(
                        spokenName: "Open the box to type in",
                        current: state.companion.open,
                        others: [state.companion.talk, state.companion.stop],
                        clearable: true
                    ) { s in
                        state.companion.open = s
                    }
                }

                SettingsRow(title: "Stop everything") {
                    ShortcutKeys(["Esc", "Esc"])
                }

                SettingsRow(
                    title: "Another way to stop everything",
                    subtitle: state.shortcutNote,
                    subtitleColor: P.cutaway
                ) {
                    ShortcutRecorder(
                        spokenName: "Another way to stop everything",
                        current: state.companion.stop,
                        others: [state.companion.talk, state.companion.open],
                        clearable: true
                    ) { s in
                        state.companion.stop = s
                    }
                }

                WheelShortcutRow(state: state)

                SettingsRow(title: "Say yes or no to a question") {
                    ShortcutKeys(["Return", "Esc"])
                }

                if state.companion.talk != .defaultTalk {
                    SettingsRow(title: "Keys to hold while you talk") {
                        ScreenLookTactileButton(title: "Restore ⌃⌥", variant: .secondary) { state.companion.talk = .defaultTalk }
                    }
                }
            }
        }
    }
}

// MARK: - Voice

struct SettingsVoicePane: View {
    @ObservedWhileSeen var state: AppState
    @ObservedWhileSeen var capabilities: CapabilitiesSettingsStore
    @ObservedWhileSeen var store: VoiceStackStore
    @ObservedWhileSeen var models: SpeechModels
    @ObservedWhileSeen private var notices: BuddyModel
    let navigation: SettingsNavigationState
    /// The form for a server that hears is open from the start.
    var isAdding = false
    var onCompactTitleChange: ((Bool) -> Void)? = nil

    @ViewState private var microphoneList: [AudioInputDevice] = []
    @ViewState private var isPlaying = false

    init(
        state: AppState,
        capabilities: CapabilitiesSettingsStore,
        store: VoiceStackStore,
        models: SpeechModels,
        navigation: SettingsNavigationState,
        isAdding: Bool = false,
        onCompactTitleChange: ((Bool) -> Void)? = nil
    ) {
        self.state = state
        self.capabilities = capabilities
        self.store = store
        self.models = models
        self.notices = state.overlay.model
        self.navigation = navigation
        self.isAdding = isAdding
        self.onCompactTitleChange = onCompactTitleChange
    }

    var body: some View {
        SettingsPaneScroll(pane: .voice, onCompactTitleChange: onCompactTitleChange) {
            ForEach(notices.quietNotices.filter { $0.id == AppState.voiceChangeNoticeID || $0.id.hasPrefix(AppState.substitutionPrefix) }, id: \.id) { notice in
                QuietNoticeRow(notice: notice) { pressed in
                    notices.answerNotice(pressed, to: notice.id, mark: notice.mark)
                }
                .id(notice.identity)
            }
            SettingsSection(title: "Listening to you") {
                SettingsRow(title: "Microphone", help: SettingsHelpCatalog.microphone) {
                    ScreenLookDropdown(
                        selection: Binding(
                            get: { state.companion.microphoneUID ?? "" },
                            set: { state.companion.microphoneUID = $0.isEmpty ? nil : $0 }
                        ),
                        options: microphones,
                        placeholder: "The one your Mac uses",
                        minWidth: SettingsMetrics.listWidth,
                        maxWidth: SettingsMetrics.listWidth,
                        accessibilityLabel: "Microphone"
                    )
                }
                WhoHearsOrSpeaks(part: .hearing, state: state, store: store, models: models, isAdding: isAdding)
            }

            if let problem = state.voiceProblem ?? capabilities.problem {
                NoticeLine(problem, symbol: "exclamationmark.triangle", isProblem: true, close: { (state.voiceProblem, capabilities.problem) = (nil, nil) })
            }
            SettingsSection(title: "Talking to you") {
                SettingsToggleRow(
                    title: "Read answers out loud",
                    help: SettingsHelpCatalog.speakReplies,
                    isOn: Binding(
                        get: { state.voiceOn },
                        set: { enabled in
                            let before = state.voiceOn
                            state.voiceOn = enabled
                            state.syncVoiceSettings(speakReplies: enabled) { state.voiceOn = before }
                        }
                    )
                )
                WhoHearsOrSpeaks(part: .speaking, state: state, store: store, models: models)
                if let now = store.snapshot, let voices = now.engine(.speaking, now.picked(.speaking))?.voiceOptions, !voices.isEmpty {
                    VoiceChoiceRow(title: "Voice", key: "tts_voice", picked: now.active.tts_voice, options: voices, store: store, isReplayedInput: state.isReplayedInput) {
                        ScreenLookTactileButton(symbol: "play.fill", variant: .subtle, tooltip: "Play a sample") {
                            guard !state.isReplayedInput() else { return }
                            isPlaying = true
                            Task {
                                // When nobody could say it, the row above says why.
                                if await !state.playSample() { await store.refresh() }
                                isPlaying = false
                            }
                        }
                        .disabled(isPlaying)
                    }
                }
                SettingsRow(title: "Speed") {
                    ScreenLookSliderRow(
                        value: Binding(
                            get: { state.voiceRate },
                            set: { rate in
                                let before = state.voiceRate
                                state.voiceRate = rate
                                // Map 0...1 UI slider to 0.75...1.35 Kokoro speed
                                state.syncVoiceSettings(speechRate: 0.75 + (rate * 0.60)) { state.voiceRate = before }
                            }
                        ),
                        minLabel: "Slow",
                        maxLabel: "Fast",
                        sliderWidth: 140,
                        accessibilityLabel: "Speed"
                    )
                }
                .disabled(!state.voiceOn)
            }

            SettingsSection(title: "Conversation") {
                if let now = store.snapshot {
                    if let engines = now.voice_engines, engines.filter({ $0.missing == nil }).count > 1 || now.trouble(.live) != nil {
                        WhoHearsOrSpeaks(part: .live, state: state, store: store, models: models)
                    }
                    if let modes = now.ai_interruption_modes, !modes.isEmpty {
                        let picked = modes.first { $0.id == now.active.ai_interruption_mode } ?? modes[0]
                        VoiceChoiceRow(title: "When they may interrupt you", subtitle: picked.description, key: "ai_interruption_mode", picked: picked.id, options: modes.map {
                            ScreenLookDropdownOption(value: $0.id, label: $0.label, subtitle: $0.description,
                                                     symbol: $0.allow_mid_sentence_interjection == true ? "bubble.left.and.bubble.right" : "hand.raised")
                        }, store: store, isReplayedInput: state.isReplayedInput) {}
                    }
                }
                SettingsToggleRow(
                    title: "Stay quiet while I talk to a camera",
                    isOn: Binding(
                        get: { capabilities.livestreamCameraQuietMode },
                        set: { capabilities.setLivestreamQuietMode($0) }
                    )
                )
            }

            SettingsSection(title: "Sounds") {
                SettingsRow(
                    title: "Sounds and quiet hours"
                ) {
                    ScreenLookTactileButton(
                        title: "Change…",
                        symbol: "speaker.wave.2",
                        variant: .secondary,
                        tooltip: "Choose sounds and quiet hours"
                    ) {
                        navigation.open(.profiles)
                    }
                }
            }

            AgentSeatNamesSection()
        }
        .refreshesWhenSeen {
            let microphones = state.microphones
            async let now: Void = store.refresh()
            async let downloads: Void = models.refresh()
            microphoneList = await Task.detached { microphones.inputDevices() }.value
            await state.refreshVoiceSettings()
            _ = await (now, downloads)
        }
        .onChange(of: state.status) { _, now in if now == .connected { Task { await store.refresh() } } }
    }

    private var microphones: [ScreenLookDropdownOption<String>] {
        var list = [ScreenLookDropdownOption(value: "", label: "The one your Mac uses", symbol: "mic")]
        list += microphoneList.map { ScreenLookDropdownOption(value: $0.uid, label: $0.name, symbol: "mic") }
        if let uid = state.companion.microphoneUID, MicrophoneChoice.resolve(uid: uid, in: microphoneList) == nil {
            list.append(ScreenLookDropdownOption(value: uid, label: "Not connected, so the one your Mac uses", symbol: "mic.slash"))
        }
        return list
    }
}

// MARK: - About

struct SettingsAboutPane: View {
    @ObservedWhileSeen var state: AppState
    var onCompactTitleChange: ((Bool) -> Void)? = nil

    @ViewState private var reportNote: String?
    @ViewState private var showingMembershipCard = false

    var body: some View {
        SettingsPaneScroll(pane: .about, onCompactTitleChange: onCompactTitleChange) {
            SettingsGroupCard {
                HStack(spacing: 12) {
                    XdiveBrandMark(size: 36)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("xdive")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(P.ink)
                        Text("Version \(Xdive.buildIdentity()) · Open source · Works with every AI")
                            .font(T.callout)
                            .foregroundStyle(P.ink2)
                    }
                    Spacer(minLength: 12)
                    ScreenLookTactileButton(title: "Membership card", variant: .secondary) { showingMembershipCard = true }
                }
                .padding(.horizontal, SettingsMetrics.rowHorizontalPadding)
                .padding(.vertical, 12)
            }
            .sheet(isPresented: $showingMembershipCard) {
                ScreenOpener.open("screen:xdive/membership-card") { MembershipCardSheet(state: state) }
            }

            SettingsSection(title: "If something goes wrong") {
                SettingsRow(
                    title: "Report for support",
                    help: SettingsHelpCatalog.diagnosticReport
                ) {
                    HStack(spacing: 8) {
                        if let reportNote {
                            Text(reportNote)
                                .font(T.caption)
                                .foregroundStyle(P.landed)
                        }
                        ScreenLookTactileButton(title: "Copy report", variant: .secondary) {
                            reportNote = state.pasteboard.write(state.diagnosticReport()) ? "Copied" : "Could not copy"
                        }
                    }
                }
            }
        }
    }
}

// MARK: - Unified Settings Primitives (ONE Card, ONE Row, ONE Segmented Control, ZERO Card-in-Card)

/// The top of a Settings page: what it is about, and its name.
struct SettingsPaneHeroHeader: View {
    let pane: SettingsView.Pane

    var body: some View {
        if pane == .about {
            PageTop(pane.rawValue) { XdiveBrandMark(size: 40) }
        } else {
            PageTop(pane.rawValue, symbol: pane.iconSymbol)
        }
    }
}

/// Raycast-grade progressive top-edge blur + window-surface opacity scrim pinned to the top
/// of every Settings detail pane (`SettingsPaneScroll`, `ProfileSetupView`, `SettingsHistoryPane`)
/// so scrolled headings and cards dissolve cleanly BEFORE touching `< >` or the compact pane title.
struct SettingsTopScrollFadeScrim: View {
    /// `0.0` at rest (`scrollOffset <= 16pt`) → `1.0` once scrolled past `48pt`.
    let progress: Double
    /// Optional surface color override for headless `ImageRenderer` proofs; defaults to native window surface.
    var surfaceColor: Color? = nil

    @Environment(\.colorScheme) private var colorScheme

    static func progress(forScrollOffset offset: CGFloat) -> Double {
        let start = SettingsMetrics.topFadeStartScrollOffset
        let full = SettingsMetrics.topFadeFullScrollOffset
        guard full > start else { return offset > start ? 1.0 : 0.0 }
        return min(1.0, max(0.0, Double((offset - start) / (full - start))))
    }

    /// Airy Raycast-style translucent material mask across `0...62pt` (never solid opaque):
    /// `0.90` at top → `0.55` at `55%` → `0.00` at bottom so scrolled content softly blurs behind `< >`.
    static let materialMaskStops: [(location: CGFloat, opacity: Double)] = [
        (0.00, 0.90),
        (0.55, 0.55),
        (1.00, 0.00),
    ]

    /// Gentle translucent surface tint across `0...62pt` (never `1.0` opaque wall):
    /// `0.76` at top → `0.48` at `45%` → `0.16` at `78%` → `0.00` at bottom so scrolled text
    /// softly ghosts behind `< >` and the compact pane title.
    static let gradientStops: [(location: CGFloat, opacity: Double)] = [
        (0.00, 0.76),
        (0.45, 0.48),
        (0.78, 0.16),
        (1.00, 0.00),
    ]

    private var resolvedSurface: Color {
        if let surfaceColor { return surfaceColor }
        return Color(nsColor: .windowBackgroundColor)
    }

    private var alphaMask: LinearGradient {
        LinearGradient(
            stops: Self.materialMaskStops.map {
                Gradient.Stop(color: Color.black.opacity($0.opacity), location: $0.location)
            },
            startPoint: .top,
            endPoint: .bottom
        )
    }

    private var colorGradient: LinearGradient {
        let base = resolvedSurface
        return LinearGradient(
            stops: Self.gradientStops.map {
                Gradient.Stop(color: base.opacity($0.opacity), location: $0.location)
            },
            startPoint: .top,
            endPoint: .bottom
        )
    }

    var body: some View {
        let clamped = min(1.0, max(0.0, progress))
        ZStack {
            Rectangle()
                .fill(.ultraThinMaterial)
                .mask(alphaMask)
            colorGradient
        }
        .frame(maxWidth: .infinity)
        .frame(height: SettingsMetrics.topFadeHeight)
        .opacity(clamped)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

private struct SettingsScrollTelemetry: Equatable {
    var collapsed: Bool
    var fadeProgress: Double
}

/// Applies macOS 15+ scroll geometry collapse tracking (`heroCollapseScrollOffset`),
/// a scroll-driven progressive top-edge blur/opacity fade scrim (`SettingsTopScrollFadeScrim`),
/// and macOS 26+ soft top scroll edge dissolution behind the unified Liquid Glass toolbar.
struct SettingsScrollChromeModifier: ViewModifier {
    var onCompactTitleChange: ((Bool) -> Void)?
    @ViewState private var fadeProgress: Double = 0

    func body(content: Content) -> some View {
        content
            .modifier(
                ScrollGeometryCollapseModifier(
                    onCompactTitleChange: onCompactTitleChange,
                    onFadeProgressChange: { next in
                        guard abs(fadeProgress - next) > 0.01 else { return }
                        withAnimation(Theme.Motion.snappy) {
                            fadeProgress = next
                        }
                    }
                )
            )
            .modifier(SoftTopScrollEdgeModifier())
            .overlay(alignment: .top) {
                SettingsTopScrollFadeScrim(progress: fadeProgress)
                    .ignoresSafeArea(.container, edges: .top)
                    .allowsHitTesting(false)
            }
    }
}

private struct ScrollGeometryCollapseModifier: ViewModifier {
    var onCompactTitleChange: ((Bool) -> Void)?
    var onFadeProgressChange: (Double) -> Void

    func body(content: Content) -> some View {
        if #available(macOS 15.0, *) {
            content.onScrollGeometryChange(for: SettingsScrollTelemetry.self) { geo in
                let offset = max(0, geo.contentOffset.y + geo.contentInsets.top)
                let rawProgress = SettingsTopScrollFadeScrim.progress(forScrollOffset: offset)
                let quantized = (rawProgress * 20).rounded() / 20
                return SettingsScrollTelemetry(
                    collapsed: offset > SettingsMetrics.heroCollapseScrollOffset,
                    fadeProgress: quantized
                )
            } action: { _, next in
                onCompactTitleChange?(next.collapsed)
                onFadeProgressChange(next.fadeProgress)
            }
        } else {
            content
        }
    }
}

private struct SoftTopScrollEdgeModifier: ViewModifier {
    func body(content: Content) -> some View {
        if #available(macOS 26.0, *) {
            content.scrollEdgeEffectStyle(.soft, for: .top)
        } else {
            content
        }
    }
}

/// The page every Settings pane is made of. Only the sections on screen are built, so a long pane opens as fast as a
/// short one. Give it the sections side by side: a stack around several of them would be built whole.
struct SettingsPaneScroll<Content: View>: View {
    let pane: SettingsView.Pane
    var onCompactTitleChange: ((Bool) -> Void)? = nil
    @ViewBuilder let content: () -> Content

    var body: some View {
        ScrollView(.vertical, showsIndicators: false) {
            LazyVStack(alignment: .leading, spacing: SettingsMetrics.sectionSpacing) {
                SettingsPaneHeroHeader(pane: pane)
                content()
            }
            .padding(.horizontal, SettingsMetrics.contentHorizontalPadding)
            .padding(.top, 8)
            .padding(.bottom, 24)
        }
        .modifier(SettingsScrollChromeModifier(onCompactTitleChange: onCompactTitleChange))
    }
}

/// Canonical Settings card: the shared quiet glass face, with no border, rim or shadow. The rows inside say where it
/// ends; only things you click wear a border.
/// ZERO horizontal padding on the container itself: every child `SettingsRow` enforces the exact canonical `16pt`
/// left/right horizontal inset so every right-edge control aligns pixel-exact.
struct SettingsGroupCard<Content: View>: View {
    @ViewBuilder let content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            content()
        }
        .padding(.vertical, 2)
        .frame(maxWidth: .infinity, alignment: .leading)
        .clipShape(RoundedRectangle(cornerRadius: SettingsMetrics.cardCornerRadius, style: .continuous))
        .background(GlassSurfaceBackground(cornerRadius: SettingsMetrics.cardCornerRadius))
    }
}

/// Clean sentence-case section heading placed ABOVE a canonical `SettingsGroupCard` (ZERO ALL-CAPS).
struct SettingsSection<Content: View>: View {
    let title: String
    @ViewBuilder let content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Space.s8) {
            Text(title)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(P.ink3)
                .padding(.horizontal, Theme.Space.s4)

            SettingsGroupCard {
                content()
            }
        }
    }
}

/// Fields for something new, with Cancel and Add under them, and why it didn't work.
struct SettingsAddForm<Fields: View>: View {
    var press = "Add"
    let canAdd: Bool
    /// What was added is being tried.
    var isTrying = false
    let problem: String?
    var remove: (() -> Void)?
    let cancel: () -> Void
    let add: () -> Void
    @ViewBuilder let fields: () -> Fields

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            fields()
            HStack(spacing: 8) {
                if let remove { ScreenLookTactileButton(title: "Remove", variant: .destructive, action: remove) }
                Text(problem ?? "").font(T.caption).foregroundStyle(P.cutaway).fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                if isTrying { WaitRing() }
                ScreenLookTactileButton(title: "Cancel", variant: .secondary, action: cancel)
                ScreenLookTactileButton(title: press, variant: .primary, action: add).disabled(!canAdd || isTrying)
            }
        }
        .padding(.horizontal, ScreenLookMetrics.rowHorizontalPadding)
        .padding(.vertical, 10)
    }
}

extension SettingsToggleRow {
    /// The shared switch row, with a setting's help behind its question mark.
    init(title: String, subtitle: String? = nil, help: SettingHelpContent, isOn: Binding<Bool>) {
        self.init(title: title, subtitle: subtitle, help: AnyView(SettingHelpButton(help)), isOn: isOn)
    }
}

/// Keep a common alignment column even when the symbols have different widths.
struct SettingsIcon: View {
    let symbol: String
    var selected: Bool = false
    var size: CGFloat = 22

    var body: some View {
        Image(systemName: symbol)
            .font(.system(size: round(size * 0.62), weight: .medium))
            .foregroundStyle(selected ? P.ink : P.ink2)
            .frame(width: size, height: size)
            .accessibilityHidden(true)
    }
}

/// Static toolbar header used in headless `ImageRenderer` proofs (where AppKit's `NSToolbar` is
/// absent) showing the macOS 26 `< >` Liquid Glass Back/Forward capsule and the scroll-collapsed
/// 15pt semibold pane title right beside it.
struct SettingsStaticToolbarHeader: View {
    let title: String
    var canGoBack: Bool = false
    var canGoForward: Bool = false
    var showCompactTitle: Bool = false

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let isDark = colorScheme == .dark
        let capsuleFill = isDark ? Color.white.opacity(0.08) : Color.white.opacity(0.88)
        let capsuleBorder = isDark ? Color.white.opacity(0.14) : Color.black.opacity(0.09)

        HStack(spacing: 10) {
            HStack(spacing: 0) {
                Image(systemName: "chevron.left")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(canGoBack ? P.ink : P.ink3.opacity(0.45))
                    .frame(width: 28, height: 26)
                Rectangle()
                    .fill(isDark ? Color.white.opacity(0.10) : Color.black.opacity(0.08))
                    .frame(width: 0.5, height: 14)
                Image(systemName: "chevron.right")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(canGoForward ? P.ink : P.ink3.opacity(0.45))
                    .frame(width: 28, height: 26)
            }
            .background(
                Capsule(style: .continuous)
                    .fill(capsuleFill)
                    .shadow(color: Color.black.opacity(isDark ? 0.24 : 0.06), radius: 2, y: 1)
            )
            .overlay(
                Capsule(style: .continuous)
                    .strokeBorder(capsuleBorder, lineWidth: 0.5)
            )

            if showCompactTitle {
                Text(title)
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(P.ink)
                    .lineLimit(1)
            }

            Spacer(minLength: 0)
        }
        .padding(.horizontal, SettingsMetrics.contentHorizontalPadding)
        .frame(height: 44)
    }
}

// MARK: - Sidebar

/// The Settings sidebar: search, the active profile, and a row for each pane. It draws on its own, so pointing and
/// searching never touch the open pane.
private struct SettingsSidebar: View {
    let state: AppState
    let profiles: ProfileSetupController
    @ObservedObject var navigation: SettingsNavigationState
    @ViewState private var search = ""

    var body: some View {
        let panes = SettingsView.Pane.matching(search)
        List {
            Section {
                ScreenLookSearchField(
                    prompt: "Search settings",
                    text: $search,
                    onSubmit: { panes.first.map(navigation.open) }
                )
                .listRowInsets(EdgeInsets(top: 2, leading: 0, bottom: 6, trailing: 0))
                .listRowBackground(Color.clear)
            }

            if search.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                Section {
                    SettingsSidebarActiveProfile(state: state, profiles: profiles, navigation: navigation)
                        .listRowInsets(EdgeInsets(top: 2, leading: 0, bottom: 4, trailing: 0))
                        .listRowBackground(Color.clear)
                }
            }

            if panes.isEmpty {
                SettingsSidebarNoMatches { search = "" }
                    .padding(.vertical, 16)
                    .listRowBackground(Color.clear)
            } else {
                Section {
                    ForEach(panes) { pane in
                        SettingsSidebarPaneRow(pane: pane, selected: navigation.selectedPane == pane) { navigation.open(pane) }
                            .listRowInsets(EdgeInsets(top: 1, leading: 0, bottom: 1, trailing: 0))
                            .listRowBackground(Color.clear)
                    }
                }
            }
        }
        .listStyle(.sidebar)
    }
}

/// The profile row with live data. Only this row follows `AppState`, so the rest of the sidebar stays still.
private struct SettingsSidebarActiveProfile: View {
    @ObservedWhileSeen var state: AppState
    @ObservedWhileSeen var profiles: ProfileSetupController
    @ObservedObject var navigation: SettingsNavigationState

    var body: some View {
        SettingsSidebarProfileRow(
            profile: SettingsView.sidebarProfileSummary(of: profiles, in: state),
            selected: navigation.selectedPane == .profiles
        ) { navigation.open(.profiles) }
            .task { await profiles.refresh() }
    }
}

struct SettingsSidebarProfileRow: View {
    let profile: PersonProfileSummary
    let selected: Bool
    let action: () -> Void

    private var voiceStatus: String {
        profile.voiceSignature.completed ? "Your voice is set up" : "Your voice isn't set up"
    }

    var body: some View {
        SettingsSidebarRow(selected: selected, cornerInset: SettingsMetrics.sidebarProfileRowCornerInset, action: action) {
            HStack(spacing: 10) {
                PersonalSignatureOrb(profile: profile, size: 30)
                    .padding(2)
                VStack(alignment: .leading, spacing: 1) {
                    Text(profile.shownName)
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(P.ink)
                        .lineLimit(1)
                    Text(voiceStatus)
                        .font(.system(size: 10.5))
                        .foregroundStyle(P.ink3)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                        .multilineTextAlignment(.leading)
                }
                Spacer(minLength: 4)
                Image(systemName: "chevron.right")
                    .font(.system(size: 9.5, weight: .semibold))
                    .foregroundStyle(P.ink3)
            }
        }
        .accessibilityLabel("\(profile.shownName). \(voiceStatus). Opens Settings, \"Your name, voice and face\".")
    }
}

struct SettingsSidebarPaneRow: View {
    let pane: SettingsView.Pane
    let selected: Bool
    let action: () -> Void

    var body: some View {
        SettingsSidebarRow(selected: selected, action: action) {
            HStack(spacing: 9) {
                SettingsIcon(symbol: pane.iconSymbol, selected: selected, size: SettingsMetrics.sidebarIconSize)
                Text(pane.rawValue)
                    .font(.system(size: 13, weight: selected ? .semibold : .regular))
                    .foregroundStyle(selected ? P.ink : P.ink2)
                    .lineLimit(1)
                Spacer(minLength: 0)
            }
        }
    }
}

/// One clickable row: clear at rest, a quiet fill under the pointer, and a stronger one when its pane is open.
struct SettingsSidebarRow<Label: View>: View {
    let selected: Bool
    var cornerInset = SettingsMetrics.sidebarRowCornerInset
    let action: () -> Void
    @ViewBuilder let label: () -> Label

    @ViewState private var hovered = false
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: SettingsMetrics.sidebarRowCornerRadius, style: .continuous)
        let strength = colorScheme == .dark ? (selected ? 0.10 : 0.05) : (selected ? 0.065 : 0.035)
        Button(action: action) {
            label()
                .padding(.leading, cornerInset)
                .padding(.vertical, cornerInset)
                .padding(.trailing, SettingsMetrics.sidebarRowTrailingPadding)
                .background(shape.fill((colorScheme == .dark ? Color.white : .black).opacity(selected || hovered ? strength : 0)))
                .contentShape(shape)
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

private struct SettingsSidebarNoMatches: View {
    let clear: () -> Void

    var body: some View {
        VStack(spacing: 6) {
            Text("No matching settings")
                .font(T.callout)
                .foregroundStyle(P.ink3)
            Button("Clear search", action: clear)
                .buttonStyle(LinkButton(color: P.ink2))
        }
        .frame(maxWidth: .infinity)
    }
}

// MARK: - Static Sidebar Fallback for ImageRenderer Proof Sheets

/// Unified `10pt` continuous corner radius search field used in `ImageRenderer` static snapshots.
private struct SettingsSidebarSearchPill: View {
    @Binding var searchText: String
    let isStatic: Bool
    var onSubmitFirst: (() -> Void)? = nil

    var body: some View {
        ScreenLookSearchField(
            prompt: "Search settings",
            text: $searchText,
            isStatic: isStatic,
            height: 29,
            onSubmit: onSubmitFirst
        )
    }
}

/// Floating Liquid Glass sidebar column used in static snapshots (`ImageRenderer`) where AppKit's
/// `NSSplitView` cannot be rendered directly. Matches macOS 26 Tahoe's floating sidebar geometry.
struct SettingsSidebarColumn: View {
    @Binding var selectedPane: SettingsView.Pane?
    @Binding var searchText: String
    let profile: PersonProfileSummary
    var showTrafficLights: Bool = false
    var cornerRadius: CGFloat = Theme.Radius.tahoeSidebar

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.livingAvatarStatic) private var isStatic

    private var filteredPanes: [SettingsView.Pane] {
        SettingsView.Pane.matching(searchText)
    }

    var body: some View {
        let isDark = colorScheme == .dark
        let glassFill = isDark
            ? Color(.sRGB, red: 0.125, green: 0.13, blue: 0.145, opacity: 0.94)
            : Color(.sRGB, red: 0.975, green: 0.975, blue: 0.978, opacity: 0.96)
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        let contentInset = Theme.Radius.tahoeSidebarInset

        VStack(alignment: .leading, spacing: 0) {
            if showTrafficLights {
                HStack(spacing: 8) {
                    Circle().fill(Color(.sRGB, red: 1.0, green: 0.373, blue: 0.337, opacity: 1)).frame(width: 12, height: 12)
                    Circle().fill(Color(.sRGB, red: 0.996, green: 0.737, blue: 0.180, opacity: 1)).frame(width: 12, height: 12)
                    Circle().fill(Color(.sRGB, red: 0.157, green: 0.784, blue: 0.251, opacity: 1)).frame(width: 12, height: 12)
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 14)
                .padding(.top, 14)
                .padding(.bottom, 6)
            }

            SettingsSidebarSearchPill(
                searchText: $searchText,
                isStatic: isStatic,
                onSubmitFirst: {
                    if let first = filteredPanes.first {
                        selectedPane = first
                    }
                }
            )
            .padding(.horizontal, contentInset)
            .padding(.top, showTrafficLights ? 6 : contentInset)
            .padding(.bottom, 10)

            SettingsSidebarProfileRow(profile: profile, selected: (selectedPane ?? .general) == .profiles) {
                searchText = ""
                selectedPane = .profiles
            }
            .padding(.horizontal, contentInset)
            .padding(.bottom, 10)

            if isStatic {
                paneListContent
            } else {
                ScrollView(.vertical, showsIndicators: false) {
                    paneListContent
                }
            }
        }
        .frame(maxHeight: .infinity, alignment: .top)
        .background {
            ZStack {
                shape.fill(glassFill)
                    .shadow(color: Color.black.opacity(isDark ? 0.34 : 0.08), radius: 10, y: 4)
                shape.inset(by: 0.5)
                    .stroke(Color.white.opacity(isDark ? 0.14 : 0.85), lineWidth: 1)
                    .offset(y: 0.75)
                    .mask(shape)
                shape.strokeBorder(
                    isDark ? Color.white.opacity(0.08) : Color.black.opacity(0.06),
                    lineWidth: 0.75
                )
            }
        }
        .clipShape(shape)
    }

    @ViewBuilder
    private var paneListContent: some View {
        if filteredPanes.isEmpty {
            SettingsSidebarNoMatches { searchText = "" }
                .padding(.top, 24)
        } else {
            VStack(spacing: 2) {
                ForEach(filteredPanes) { pane in
                    SettingsSidebarPaneRow(pane: pane, selected: (selectedPane ?? .general) == pane) { selectedPane = pane }
                }
            }
            .padding(.horizontal, Theme.Radius.tahoeSidebarInset)
            .padding(.bottom, Theme.Radius.tahoeSidebarInset)
        }
    }
}

// MARK: - Unified DATA-Driven Screen Look Switcher (Canonical `screen-look-presets.json`)

/// Renders all canonical Screen Look presets loaded from bundled `screen-look-presets.json`
/// (`Theme.presets`, resolved from `tools/screen-look/read-data/resolve-screen-look-palette.js`)
/// in a clean responsive 4-column swatch grid with live instant switching across native surfaces
/// and embedded WKWebViews.
struct ScreenLookPickerRow: View {
    @Binding var selection: String
    var presets: [ScreenLookPreset] = Theme.presets

    private let gridColumns = [
        GridItem(.flexible(minimum: 112), spacing: 10),
        GridItem(.flexible(minimum: 112), spacing: 10),
        GridItem(.flexible(minimum: 112), spacing: 10),
        GridItem(.flexible(minimum: 112), spacing: 10),
    ]

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Space.s8) {
            HStack(spacing: 5) {
                Text("Colors")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(P.ink3)
                SettingHelpButton(SettingsHelpCatalog.screenLook)
            }
            .padding(.horizontal, Theme.Space.s4)

            LazyVGrid(columns: gridColumns, spacing: 10) {
                ForEach(presets) { preset in
                    let isSelected = preset.id.caseInsensitiveCompare(selection) == .orderedSame
                    ScreenLookOptionCard(
                        preset: preset,
                        selected: isSelected
                    ) {
                        withAnimation(Theme.Motion.snappy) {
                            selection = preset.id
                        }
                    }
                }
            }
        }
    }
}

private struct ScreenLookOptionCard: View {
    let preset: ScreenLookPreset
    let selected: Bool
    let action: () -> Void

    @ViewState private var hovered = false
    @Environment(\.colorScheme) private var colorScheme

    private func swatchColor(_ hex: String) -> Color {
        Theme.color(hex: hex)
    }

    var body: some View {
        let isDark = colorScheme == .dark
        let swatch = preset.swatch(isDark: isDark)
        let cardInset: CGFloat = 6
        let previewRadius = Theme.Radius.concentricInner(outer: Theme.Radius.card, inset: cardInset)
        let innerPreviewInset: CGFloat = 4
        let innerBarRadius = Theme.Radius.concentricInner(outer: previewRadius, inset: innerPreviewInset)
        let shape = RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous)
        let previewShape = RoundedRectangle(cornerRadius: previewRadius, style: .continuous)
        let bg = swatchColor(swatch.background)
        let surface = swatchColor(swatch.surface)
        let accent = swatchColor(swatch.accent)
        let ink = swatchColor(swatch.ink)

        Button(action: action) {
            VStack(alignment: .leading, spacing: 7) {
                // Miniature live Screen Look preview chip (ground + raised surface + ink bars + accent pill)
                ZStack(alignment: .topLeading) {
                    previewShape.fill(bg)

                    VStack(alignment: .leading, spacing: 5) {
                        HStack(spacing: 4) {
                            Circle().fill(accent).frame(width: 7, height: 7)
                            Capsule().fill(ink.opacity(0.72)).frame(width: 28, height: 4)
                            Spacer(minLength: 2)
                            Circle().fill(ink.opacity(0.24)).frame(width: 5, height: 5)
                        }

                        RoundedRectangle(cornerRadius: innerBarRadius, style: .continuous)
                            .fill(surface)
                            .overlay(
                                RoundedRectangle(cornerRadius: innerBarRadius, style: .continuous)
                                    .strokeBorder(ink.opacity(0.12), lineWidth: 0.5)
                            )
                            .overlay(alignment: .leading) {
                                HStack(spacing: 4) {
                                    Capsule().fill(ink.opacity(0.42)).frame(width: 26, height: 3.5)
                                    Spacer(minLength: 2)
                                    Capsule().fill(accent).frame(width: 14, height: 6)
                                }
                                .padding(.horizontal, 5)
                            }
                            .frame(height: 16)
                    }
                    .padding(innerPreviewInset)
                }
                .frame(height: 40)
                .overlay(
                    previewShape.strokeBorder(
                        selected ? accent.opacity(0.85) : ink.opacity(0.14),
                        lineWidth: selected ? 1.5 : 0.75
                    )
                )

                HStack(spacing: 4) {
                    Text(preset.name)
                        .font(.system(size: 12, weight: selected ? .semibold : .medium))
                        .foregroundStyle(selected ? P.ink : P.ink2)
                        .lineLimit(1)
                    Spacer(minLength: 2)
                    if selected {
                        Image(systemName: "checkmark")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(P.canopy)
                            .accessibilityHidden(true)
                    }
                }
                .padding(.horizontal, 2)
            }
            .padding(.top, cardInset)
            .padding(.horizontal, cardInset)
            .padding(.bottom, 7)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(GlassSurfaceBackground(elevated: selected, hovered: hovered, cornerRadius: Theme.Radius.card))
            .contentShape(shape)
        }
        .buttonStyle(TactilePressStyle())
        .onHover { hovered = $0 }
        .help(preset.subtitle)
        .accessibilityLabel("Colors: \(preset.name), \(preset.subtitle)")
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

// MARK: - Unified DATA-Driven Multi-Style Avatar Picker (Characters, Dimensional, Globs, Geometric, 3D VRM, + Custom Packs)

/// Renders ALL styles loaded from `AvatarStyleRegistry` (`styles.json` + `~/.xdive/avatar-styles/<slug>/`)
/// plus the `"Create your own characters"` card in a clean responsive 2-column grid of unified
/// lifted-vs-flat `TactileButtonFace` cards (pure `#FFFFFF` white in light mode, neutral recessed
/// unselected cards, zero card-in-card, zero yellow/beige tint).
struct AvatarStylePickerRow: View {
    @ObservedWhileSeen private var styleStore: AvatarStyleStore = .shared
    var overrideSelection: AvatarStylePreference? = nil
    var registry: AvatarStyleRegistry = .shared

    private var activeStyle: AvatarStylePreference? {
        overrideSelection ?? styleStore.style
    }

    private var displayedStyles: [AvatarStyleDefinition] {
        if registry === styleStore.registry {
            return styleStore.availableStyles
        }
        return registry.styles
    }

    private let gridColumns = [
        GridItem(.flexible(minimum: 160), spacing: 10),
        GridItem(.flexible(minimum: 160), spacing: 10),
    ]

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Space.s8) {
            HStack(spacing: 5) {
                Text(SettingsHelpCatalog.agentAvatars.title)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(P.ink3)
                SettingHelpButton(SettingsHelpCatalog.agentAvatars)
            }
            .padding(.horizontal, Theme.Space.s4)

            LazyVGrid(columns: gridColumns, spacing: 10) {
                AvatarStyleOptionCard(definition: nil, families: displayedStyles, selected: activeStyle == nil) { choose(nil) }
                ForEach(displayedStyles) { definition in
                    let isSelected = activeStyle.map(definition.matches) ?? false
                    AvatarStyleOptionCard(definition: definition, selected: isSelected) { choose(definition.preference) }
                }

                CreateCustomAvatarsCard()
            }
        }
        .refreshesWhenSeen {
            if registry === styleStore.registry {
                await Task.detached { [styleStore] in styleStore.refreshAvailableStyles() }.value
            }
        }
    }

    private func choose(_ style: AvatarStylePreference?) {
        withAnimation(Theme.Motion.snappy) { styleStore.style = style }
    }
}

/// Companion action card in `Settings > "General and colors" > Faces` that copies an L082 banana-explicit
/// self-contained prompt instructing any AI to propose 3 personalized styles, generate 24+ portraits
/// (with connected tools OR clean Gemini/ChatGPT manual fallback), and drop them into
/// `~/.xdive/avatar-styles/<style-slug>/` for zero-recompile auto-discovery.
struct CreateCustomAvatarsCard: View {
    var copyHandler: ((String) -> Void)? = nil

    @ViewState private var copied = false
    @ViewState private var hovered = false
    @ViewState private var resetTask: Task<Void, Never>?
    var body: some View {
        Button(action: copyPromptToClipboard) {
            VStack(spacing: Theme.Space.s8) {
                Image(systemName: "sparkles")
                    .font(.system(size: 22, weight: .medium))
                    .foregroundStyle(P.canopy)
                    .frame(height: 48)
                    .frame(maxWidth: .infinity)

                Text(copied ? CustomAvatarPromptCatalog.copiedButtonTitle : CustomAvatarPromptCatalog.cardTitle)
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(copied ? P.landed : P.ink2)
                    .lineLimit(1)
            }
            .padding(.horizontal, Theme.Space.s12)
            .padding(.vertical, 10)
            .frame(maxWidth: .infinity)
            .background(GlassSurfaceBackground(hovered: hovered, cornerRadius: Theme.Radius.card))
            .contentShape(RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous))
        }
        .buttonStyle(TactilePressStyle())
        .onHover { hovered = $0 }
        .onDisappear { resetTask?.cancel() }
        .xdiveTooltip(CustomAvatarPromptCatalog.buttonTitle)
        .accessibilityLabel(CustomAvatarPromptCatalog.buttonTitle)
    }

    func copyPromptToClipboard() {
        let text = CustomAvatarPromptCatalog.prompt
        if let copyHandler {
            copyHandler(text)
        } else {
            let pb = NSPasteboard.general
            pb.clearContents()
            pb.setString(text, forType: .string)
        }
        withAnimation(Theme.Motion.snappy) {
            copied = true
        }
        resetTask?.cancel()
        resetTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 2_200_000_000)
            guard !Task.isCancelled else { return }
            withAnimation(Theme.Motion.snappy) {
                copied = false
            }
        }
    }
}

private struct AvatarStyleOptionCard: View {
    /// Nil: a character from any of the families.
    let definition: AvatarStyleDefinition?
    var families: [AvatarStyleDefinition] = []
    let selected: Bool
    let action: () -> Void

    @ViewState private var hovered = false

    private var title: String { definition?.title ?? "Every family" }
    private var subtitle: String { definition?.subtitle ?? "Each AI has its own, from any of them" }

    var body: some View {
        Button(action: action) {
            Group { if let definition { previewTrio(definition) } else { oneOfEach } }
                .frame(height: 48)
                .frame(maxWidth: .infinity)
                .padding(Theme.Space.s12)
                .background(GlassSurfaceBackground(elevated: selected, hovered: hovered, cornerRadius: Theme.Radius.card))
                .contentShape(RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous))
        }
        .buttonStyle(TactilePressStyle())
        .onHover { hovered = $0 }
        .accessibilityLabel("\(title): \(subtitle)")
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    /// Three of them, each from another family.
    private var oneOfEach: some View {
        HStack(alignment: .bottom, spacing: 8) {
            ForEach(Array(families.filter { $0.kind == .imagePack && !$0.everyEmoji }.prefix(3).enumerated()), id: \.element.id) { place, family in
                LivingActorAvatar(
                    actorId: ImagePackAvatarRenderer.previewAvatars(for: family, preferredStems: [], count: place + 1).last ?? family.id,
                    size: place == 1 ? 40 : 30,
                    speaking: false,
                    lookOverride: CGPoint(x: 0.25 * Double(1 - place), y: -0.04),
                    styleOverride: family.preference,
                    definitionOverride: family
                )
            }
        }
    }

    @ViewBuilder
    private func previewTrio(_ definition: AvatarStyleDefinition) -> some View {
        switch definition.kind {
        case .illustratedCharacter:
            HStack(alignment: .bottom, spacing: 8) {
                LivingActorAvatar(
                    actorId: "Ada",
                    size: 30,
                    speaking: false,
                    lookOverride: CGPoint(x: 0.35, y: -0.05),
                    styleOverride: .illustratedCharacter
                )
                LivingActorAvatar(
                    actorId: "Neon",
                    size: 40,
                    speaking: false,
                    lookOverride: CGPoint(x: 0.0, y: -0.06),
                    styleOverride: .illustratedCharacter
                )
                LivingActorAvatar(
                    actorId: "Theo",
                    size: 30,
                    speaking: false,
                    lookOverride: CGPoint(x: -0.35, y: -0.05),
                    styleOverride: .illustratedCharacter
                )
            }
        case .imagePack:
            let stems = ImagePackAvatarRenderer.previewAvatars(
                for: definition,
                preferredStems: ["lisa", "maya", "alec"],
                count: 3
            )
            let leftId = stems.indices.contains(0) ? stems[0] : "Ada"
            let centerId = stems.indices.contains(1) ? stems[1] : leftId
            let rightId = stems.indices.contains(2) ? stems[2] : leftId
            HStack(alignment: .bottom, spacing: 8) {
                LivingActorAvatar(
                    actorId: leftId,
                    size: 30,
                    speaking: false,
                    lookOverride: CGPoint(x: 0.25, y: -0.04),
                    styleOverride: definition.preference,
                    definitionOverride: definition
                )
                LivingActorAvatar(
                    actorId: centerId,
                    size: 40,
                    speaking: false,
                    lookOverride: CGPoint(x: 0.0, y: -0.04),
                    styleOverride: definition.preference,
                    definitionOverride: definition
                )
                LivingActorAvatar(
                    actorId: rightId,
                    size: 30,
                    speaking: false,
                    lookOverride: CGPoint(x: -0.25, y: -0.04),
                    styleOverride: definition.preference,
                    definitionOverride: definition
                )
            }
        case .globs:
            HStack(alignment: .bottom, spacing: 6) {
                GlobsAvatarView(
                    actorId: "Peak",
                    kindOverride: .peak,
                    emotion: .neutral,
                    size: 32,
                    speaking: false,
                    lookOverride: CGPoint(x: 0.42, y: -0.06)
                )
                GlobsAvatarView(
                    actorId: "Nimbus",
                    kindOverride: .nimbus,
                    emotion: .happy,
                    size: 42,
                    speaking: false,
                    lookOverride: CGPoint(x: 0.0, y: -0.06)
                )
                GlobsAvatarView(
                    actorId: "Clover",
                    kindOverride: .clover,
                    emotion: .wink,
                    size: 32,
                    speaking: false,
                    lookOverride: CGPoint(x: -0.42, y: -0.06)
                )
            }
        case .generated, .custom:
            HStack(alignment: .bottom, spacing: 7) {
                GeometricAvatarView(
                    actorId: "Ada",
                    shapeIdOverride: "diamond",
                    colorIdOverride: "teal",
                    size: 32,
                    speaking: false,
                    lookOverride: CGPoint(x: 0.32, y: -0.05)
                )
                GeometricAvatarView(
                    actorId: "Neon",
                    shapeIdOverride: "flower",
                    colorIdOverride: "clay",
                    size: 42,
                    speaking: false,
                    lookOverride: CGPoint(x: 0.0, y: -0.05)
                )
                GeometricAvatarView(
                    actorId: "Theo",
                    shapeIdOverride: "squircle",
                    colorIdOverride: "plum",
                    size: 32,
                    speaking: false,
                    lookOverride: CGPoint(x: -0.32, y: -0.05)
                )
            }
        case .vrm:
            HStack(alignment: .bottom, spacing: 7) {
                VrmAvatarView(
                    actorId: "Ada",
                    modelIdOverride: "vrm1-constraint-twist",
                    size: 30,
                    speaking: false,
                    lookOverride: CGPoint(x: 0.30, y: -0.05)
                )
                VrmAvatarView(
                    actorId: "Seed-san",
                    modelIdOverride: "seed-san",
                    size: 40,
                    speaking: false,
                    lookOverride: CGPoint(x: 0.0, y: -0.04)
                )
                VrmAvatarView(
                    actorId: "Nova",
                    modelIdOverride: "coral-stage",
                    size: 30,
                    speaking: false,
                    lookOverride: CGPoint(x: -0.30, y: -0.05)
                )
            }
        }
    }
}

// MARK: - Dedicated Settings -> Harnesses Pane (Open-DATA Multi-Select, Inline Setup, Context Pointers, Custom & Import)

struct SettingsHarnessesPane: View {
    @ObservedWhileSeen var state: AppState
    @ObservedWhileSeen var navigation: SettingsNavigationState
    var onCompactTitleChange: ((Bool) -> Void)? = nil

    @ViewState private var activeKindFilter: String? = nil
    @ViewState private var searchQuery: String = ""
    @ViewState private var expandedItemID: String? = nil
    @ViewState private var locallyReadyItemIDs: Set<String> = []

    // Optional Context Pointers per expanded item (~/.xdive/harness-overrides.json)
    @ViewState private var contextModeDraft: String = "none"
    @ViewState private var contextPointersDraft: [PeerContextPointer] = []
    @ViewState private var newPointerURIDraft: String = ""
    @ViewState private var contextSaveNote: String? = nil

    /// Which of the two forms at the end is open.
    @ViewState private var adding: Adding?
    private enum Adding { case one, pack }

    @ViewState private var customName: String = ""
    @ViewState private var customKind: String = "turn"
    @ViewState private var customDialect: String = ""
    @ViewState private var customEndpointOrCommand: String = ""
    @ViewState private var customDefaultModel: String = ""
    @ViewState private var customAPIKeyEnv: String = ""
    @ViewState private var customAPIKeySecret: String = ""
    @ViewState private var customSubmitting: Bool = false
    @ViewState private var customProblem: String? = nil

    /// A link to a pack, or the pack itself.
    @ViewState private var packDraft: String = ""
    @ViewState private var importSubmitting: Bool = false
    @ViewState private var importProblem: String? = nil

    /// What is installed on this computer. It fills the lists until the service answers.
    @ViewState private var localCatalogGroups: [PeerCatalogGroup] = []

    private var catalogGroups: [PeerCatalogGroup] {
        if let live = state.peerCatalog?.groups, !live.isEmpty { return live }
        return localCatalogGroups
    }

    private var allItems: [PeerCatalogItem] {
        catalogGroups.flatMap(\.items)
    }

    private var filteredItems: [PeerCatalogItem] {
        let base: [PeerCatalogItem]
        if let kind = activeKindFilter, !kind.isEmpty {
            base = catalogGroups.first(where: { $0.kind == kind })?.items
                ?? allItems.filter { $0.harnessKind == kind }
        } else {
            base = allItems
        }
        let q = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return base }
        return base.filter { item in
            let fields = [
                item.name,
                item.displayName,
                item.id,
                item.harnessKind,
                item.provider ?? "",
                item.protocolDialect ?? "",
                (item.modalities ?? []).joined(separator: " "),
            ].joined(separator: " ").lowercased()
            return fields.contains(q)
        }
    }

    private func isItemReady(_ item: PeerCatalogItem) -> Bool {
        item.installed || locallyReadyItemIDs.contains(item.id)
    }

    var body: some View {
        SettingsPaneScroll(pane: .harnesses, onCompactTitleChange: onCompactTitleChange) {
            finder
            let here = filteredItems.filter(isItemReady), others = filteredItems.filter { !isItemReady($0) }
            if !here.isEmpty { list(here, title: "On this computer") }
            if !others.isEmpty { list(others, title: "More") }
            if here.isEmpty && others.isEmpty {
                EmptyPlace("Nothing found", symbol: "magnifyingglass", press: "Show all", isSmall: true) {
                    (activeKindFilter, navigation.harnessKindFilter, searchQuery) = (nil, nil, "")
                }
            }
            yourOwn
        }
        .onAppear {
            syncFilterFromNavigation()
            rescan()
        }
        .onChange(of: navigation.harnessKindFilter) { _, _ in
            syncFilterFromNavigation()
        }
    }

    private func syncFilterFromNavigation() {
        let navFilter = navigation.harnessKindFilter?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let navFilter, !navFilter.isEmpty {
            activeKindFilter = navFilter
        } else {
            activeKindFilter = nil
        }
    }

    private func rescan() {
        // This looks through many files, so it runs once per scan, never while the pane draws.
        if state.peerCatalog?.groups.isEmpty ?? true {
            localCatalogGroups = AppState.fallbackPeerCatalogFromLocalFiles().groups
        }
        Task { await state.refreshPeerCatalog() }
    }

    // MARK: - The list: each AI once

    private var finder: some View {
        VStack(alignment: .leading, spacing: Theme.Space.s8) {
            HStack(spacing: ScreenLookControlMetrics.gap) {
                ScreenLookSearchField(prompt: "Search", text: $searchQuery)
                ScreenLookTactileButton(symbol: "arrow.clockwise", variant: .subtle, tooltip: "Look again", accessibilityLabelText: "Look again", action: rescan)
            }
            if catalogGroups.count > 1 {
                HStack(spacing: Theme.Space.s4) {
                    kindFilterChip(kind: nil, label: "All")
                    ForEach(catalogGroups) { kindFilterChip(kind: $0.kind, label: $0.label) }
                }
            }
        }
    }

    private func list(_ items: [PeerCatalogItem], title: String) -> some View {
        SettingsSection(title: title) {
            LazyVStack(alignment: .leading, spacing: 0) { ForEach(items) { row($0) } }
        }
    }

    @ViewBuilder
    private func row(_ item: PeerCatalogItem) -> some View {
        let isReady = isItemReady(item), isOpen = expandedItemID == item.id
        SettingsRow(title: item.displayName, leading: AnyView(ProviderLogoView(provider: item.id, maker: item.provider, size: 20).frame(width: 24, height: 24))) {
            Group {
                if isReady {
                    ScreenLookTactileButton(symbol: "slider.horizontal.3", variant: .subtle, isOpen: isOpen, tooltip: "Set up", accessibilityLabelText: "Set up \(item.displayName)") { toggle(item) }
                } else {
                    ScreenLookTactileButton(title: isOpen ? "Done" : "Set up", variant: .secondary, isOpen: isOpen) { toggle(item) }
                }
            }
        }
        if isOpen {
            VStack(alignment: .leading, spacing: Theme.Space.s8) {
                InlineHarnessSetupDrawer(
                    item: item,
                    state: state,
                    onRefreshCatalog: { await state.refreshPeerCatalog() },
                    onKeySaved: { _ in state.keySaved() },
                    onBecameReady: { withAnimation(Theme.Motion.snappy) { _ = locallyReadyItemIDs.insert(item.id) } }
                )
                contextPointersEditor(for: item)
            }
            .padding(.horizontal, SettingsMetrics.rowHorizontalPadding)
            .padding(.bottom, Theme.Space.s12)
        }
    }

    private func toggle(_ item: PeerCatalogItem) {
        withAnimation(Theme.Motion.snappy) {
            expandedItemID = expandedItemID == item.id ? nil : item.id
            if expandedItemID != nil { loadContextEditor(for: item) }
        }
    }

    private func kindFilterChip(kind: String?, label: String) -> some View {
        let isSelected = activeKindFilter == kind
        return Button(label) {
            withAnimation(Theme.Motion.snappy) {
                activeKindFilter = kind
                navigation.harnessKindFilter = kind
            }
        }
        .buttonStyle(ChipFilterStyle(chosen: isSelected))
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    private func loadContextEditor(for item: PeerCatalogItem) {
        let entry = HarnessOverridesStore.override(for: item.id)
        let profile = entry.contextProfile ?? PeerContextProfile(mode: "none")
        contextModeDraft = profile.mode
        contextPointersDraft = profile.pointers
        newPointerURIDraft = ""
        contextSaveNote = nil
    }

    @ViewBuilder
    private func contextPointersEditor(for item: PeerCatalogItem) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Reads first")
                    .font(T.callout.weight(.semibold))
                    .foregroundStyle(P.ink)
                Spacer(minLength: 8)
                ScreenLookSegmentedControl(
                    selection: $contextModeDraft,
                    options: [
                        ("none", "Nothing"),
                        ("pointer", "Files and links"),
                        ("room_shared", "The room"),
                    ],
                    accessibilityLabel: "What it reads first"
                )
                .frame(width: 320)
            }

            if contextModeDraft == "pointer" {
                if let slots = item.contextSlots, !slots.isEmpty {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 6) {
                            ForEach(slots, id: \.self) { slot in
                                ScreenLookTactileButton(title: "+ \(slot)", variant: .subtle) {
                                    let uri = slot.hasPrefix("file://") || slot.hasPrefix("http") ? slot : "file://\(slot)"
                                    if !contextPointersDraft.contains(where: { $0.uri == uri }) {
                                        contextPointersDraft.append(PeerContextPointer(kind: "file", uri: uri, label: slot))
                                    }
                                }
                            }
                        }
                    }
                }

                ForEach(contextPointersDraft) { pointer in
                    HStack(spacing: 8) {
                        Image(systemName: pointer.kind == "url" ? "globe" : "doc.text")
                            .font(.system(size: 11))
                            .foregroundStyle(P.ink3)
                        Text(pointer.uri)
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(P.ink)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Spacer(minLength: 6)
                        ScreenLookTactileButton(symbol: "xmark", variant: .subtle, tooltip: "Remove") {
                            contextPointersDraft.removeAll { $0.id == pointer.id }
                        }
                    }
                }

                HStack(spacing: 8) {
                    ScreenLookTextField(
                        placeholder: "A file or a link",
                        text: $newPointerURIDraft,
                        monospaced: true,
                        onSubmit: appendPointerFromDraft
                    )
                    ScreenLookTactileButton(title: "Add", variant: .secondary) { appendPointerFromDraft() }
                        .disabled(newPointerURIDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    ScreenLookTactileButton(title: "Browse…", variant: .secondary) { browsePointerFile() }
                }
            }

            HStack(spacing: 8) {
                if let contextSaveNote {
                    Text(contextSaveNote)
                        .font(T.caption)
                        .foregroundStyle(P.landed)
                }
                Spacer(minLength: 4)
                ScreenLookTactileButton(title: "Save", variant: .secondary) {
                    saveContextPointers(for: item)
                }
            }
        }
        .padding(10)
        .background(
            RoundedRectangle(cornerRadius: Theme.Radius.button, style: .continuous)
                .fill(P.glassWell)
        )
    }

    private func appendPointerFromDraft() {
        let raw = newPointerURIDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else { return }
        let kind = (raw.lowercased().hasPrefix("http://") || raw.lowercased().hasPrefix("https://")) ? "url" : "file"
        let uri = (kind == "file" && !raw.hasPrefix("file://")) ? "file://\(raw)" : raw
        if !contextPointersDraft.contains(where: { $0.uri == uri }) {
            contextPointersDraft.append(PeerContextPointer(kind: kind, uri: uri))
        }
        newPointerURIDraft = ""
    }

    private func browsePointerFile() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let uri = url.absoluteString
        if !contextPointersDraft.contains(where: { $0.uri == uri }) {
            contextPointersDraft.append(PeerContextPointer(kind: "file", uri: uri, label: url.lastPathComponent))
        }
    }

    private func saveContextPointers(for item: PeerCatalogItem) {
        var entry = HarnessOverridesStore.override(for: item.id)
        let pointers = contextModeDraft == "pointer" ? contextPointersDraft : []
        entry.contextProfile = PeerContextProfile(
            mode: contextModeDraft,
            pointers: pointers,
            maxBytes: 32768,
            inheritRoomContext: contextModeDraft == "room_shared"
        )
        let ok = HarnessOverridesStore.upsert(harnessID: item.id, entry: entry)
        contextSaveNote = ok ? "Saved" : "That wasn't saved. Try again."
    }

    // MARK: - Your own

    private var yourOwn: some View {
        SettingsSection(title: "Your own") {
            SettingsRow(title: "An AI of your own") {
                if adding != .one { ScreenLookTactileButton(title: "Add", variant: .secondary) { adding = .one } }
            }
            if adding == .one {
                SettingsAddForm(canAdd: !customSubmitting && !blank(customName) && !blank(customEndpointOrCommand), problem: customProblem, cancel: { adding = nil }, add: submitCustomAdapter) {
                    HStack(spacing: Theme.Space.s8) {
                        ScreenLookTextField(placeholder: "Name", text: $customName)
                        ScreenLookDropdown(selection: $customKind, simpleOptions: catalogGroups.map { ($0.kind, $0.label) }, placeholder: "Kind", minWidth: 168, maxWidth: 200, accessibilityLabel: "Kind")
                    }
                    ScreenLookTextField(placeholder: "What starts it, or its web address", text: $customEndpointOrCommand, monospaced: true)
                    HStack(spacing: Theme.Space.s8) {
                        ScreenLookTextField(placeholder: "How it talks to other apps (mcp or acp)", text: $customDialect, monospaced: true)
                        ScreenLookTextField(placeholder: "Which AI it uses (optional)", text: $customDefaultModel, monospaced: true)
                    }
                    HStack(spacing: Theme.Space.s8) {
                        ScreenLookTextField(placeholder: "What its key is called (optional)", text: $customAPIKeyEnv, monospaced: true)
                        ScreenLookTextField(placeholder: "Its key (optional). It stays in your Keychain.", text: $customAPIKeySecret, monospaced: true, isSecure: true)
                    }
                }
            }
            SettingsRow(title: "Several AIs from one file") {
                if adding != .pack { ScreenLookTactileButton(title: "Add", variant: .secondary) { adding = .pack } }
            }
            if adding == .pack {
                SettingsAddForm(canAdd: !importSubmitting && !blank(packDraft), problem: importProblem, cancel: { adding = nil }, add: submitCatalogPackImport) {
                    HStack(spacing: Theme.Space.s8) {
                        ScreenLookTextField(placeholder: "Link to the file, or paste what's in it", text: $packDraft, monospaced: true)
                        ScreenLookTactileButton(title: "Choose file…", variant: .secondary, action: chooseCatalogPackFile)
                    }
                }
            }
        }
    }

    private func blank(_ text: String) -> Bool { text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    private func submitCustomAdapter() {
        guard !customSubmitting else { return }
        let trimmedTarget = customEndpointOrCommand.trimmingCharacters(in: .whitespacesAndNewlines)
        let isURL = trimmedTarget.contains("://")
        let envVar = customAPIKeyEnv.trimmingCharacters(in: .whitespacesAndNewlines)
        let secret = customAPIKeySecret.trimmingCharacters(in: .whitespacesAndNewlines)

        let account = envVar.isEmpty && !secret.isEmpty ? customName.uppercased().replacingOccurrences(of: " ", with: "_") + "_API_KEY" : envVar

        let req = CustomAdapterRegistrationRequest(
            name: customName,
            harnessKind: customKind,
            protocolDialect: customDialect.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : customDialect.trimmingCharacters(in: .whitespacesAndNewlines),
            endpointURL: isURL ? trimmedTarget : nil,
            command: isURL || trimmedTarget.isEmpty ? nil : trimmedTarget,
            defaultModel: customDefaultModel.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : customDefaultModel.trimmingCharacters(in: .whitespacesAndNewlines),
            apiKeyEnv: account.isEmpty ? nil : account
        )

        customSubmitting = true
        customProblem = nil
        Task { @MainActor in
            let problem = await state.add(req, key: secret)
            customSubmitting = false
            customProblem = problem
            if problem == nil {
                adding = nil
                customName = ""
                customDialect = ""
                customEndpointOrCommand = ""
                customDefaultModel = ""
                customAPIKeyEnv = ""
                customAPIKeySecret = ""
            }
        }
    }

    private func chooseCatalogPackFile() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.json]
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url,
              let text = try? String(contentsOf: url, encoding: .utf8) else { return }
        packDraft = text
        importProblem = nil
    }

    private func submitCatalogPackImport() {
        guard !importSubmitting else { return }
        importSubmitting = true
        importProblem = nil
        let typed = packDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        let isPack = typed.hasPrefix("{") || typed.hasPrefix("[")
        Task { @MainActor in
            let result = await state.importCatalogPack(
                jsonText: isPack ? typed : nil,
                url: isPack ? nil : typed
            )
            importSubmitting = false
            importProblem = result.ok ? nil : result.message
            if result.ok {
                adding = nil
                packDraft = ""
            }
        }
    }
}
