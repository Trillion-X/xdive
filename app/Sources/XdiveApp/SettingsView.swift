import AVFoundation
import XdiveClient
import XdiveCore
import SwiftUI
import UniformTypeIdentifiers

/// Centralized Grade-5 plain-English help popovers shared across all Settings panes.
/// Explanations live here in `?` popovers rather than verbose multi-line paragraphs under rows.
enum SettingsHelpCatalog {
    static let screenLook = SettingHelpContent(
        id: "settings.screen-look",
        title: "Screen Look",
        summary: "Changes the color palette across your menu bar popover, Settings, onboarding, and on-screen overlays right away."
    )

    static let agentAvatars = SettingHelpContent(
        id: "settings.agent-avatars",
        title: "Agent avatars",
        summary: "Picks the visual style for every AI teammate across your menu bar, floating cursors, and shared layers — all loaded from your unified avatar style library."
    )

    static let inputMode = SettingHelpContent(
        id: "settings.input-mode",
        title: "Input mode",
        summary: "Pick how much control agents have over your mouse and keyboard.",
        items: [
            SettingHelpItem(
                label: "Keep mouse",
                detail: "Agents click and type in the background without touching your cursor."
            ),
            SettingHelpItem(
                label: "Guide",
                detail: "Agents highlight and point on screen while you do the clicking yourself."
            ),
            SettingHelpItem(
                label: "Take over",
                detail: "Agents move your real mouse and keyboard when an app needs direct control."
            ),
        ],
        maxWidth: 312
    )

    static let actionSpeed = SettingHelpContent(
        id: "settings.action-speed",
        title: "Action speed",
        summary: "Careful waits for your screen to settle after every step. Fast moves straight into the next action."
    )

    static let floatingVoiceOrb = SettingHelpContent(
        id: "settings.floating-voice-orb",
        title: "Floating voice orb",
        summary: "Shows the floating voice orb and status pill on your screen so you can see when xdive is listening, paused, or working. Off by default."
    )

    static let showBuddy = floatingVoiceOrb

    static let followCursor = SettingHelpContent(
        id: "settings.follow-cursor",
        title: "Follow my cursor when idle",
        summary: "Keeps the companion near your pointer while idle so you don't have to look across the screen."
    )

    static let drawingOn = SettingHelpContent(
        id: "settings.drawing-on",
        title: "Draw on screen",
        summary: "Lets xdive place boxes, arrows, numbered steps, and written notes directly on your screen. Press Esc to clear them, click a mark's × button, or right-click to erase it."
    )

    static let modelSeesDrawings = SettingHelpContent(
        id: "settings.model-sees-drawings",
        title: "Let the model see its drawings",
        summary: "Includes xdive's arrows and boxes in screenshots so the agent can check where it pointed. Always off in Private mode."
    )

    static let pointerSpeed = SettingHelpContent(
        id: "settings.pointer-speed",
        title: "Pointer speed",
        summary: "Sets how quickly the on-screen companion glides between targets when guiding or pointing."
    )

    static let pointerStyle = SettingHelpContent(
        id: "settings.pointer-style",
        title: "Pointer style",
        summary: "Switch between the standard cursor and the elastic 3-part Stretchy Arm pointer that stretches from the screen edge and bounces on clicks — for both humans and AI teammates."
    )

    static let dailyUpdates = SettingHelpContent(
        id: "settings.daily-updates",
        title: "Check for updates daily",
        summary: "Checks GitHub once a day for a newer signed release and notifies you. Nothing downloads or installs without your OK."
    )

    static let confirmRisky = SettingHelpContent(
        id: "settings.confirm-risky",
        title: "Ask before risky actions",
        summary: "Asks before sending, deleting, paying, or entering a password. When off, xdive still asks before quitting an app or closing a window or tab."
    )

    static let countdown = SettingHelpContent(
        id: "settings.countdown",
        title: "Confirmation countdown",
        summary: "How many seconds xdive waits for your OK before canceling a risky step. Nothing happens unless you approve it."
    )

    static let allowDrive = SettingHelpContent(
        id: "settings.allow-drive",
        title: "Allow Drive mode",
        summary: "Lets agents use your real mouse and keyboard when an app needs direct control. Press Esc twice anytime to stop immediately."
    )

    static let pointerTolerance = SettingHelpContent(
        id: "settings.pointer-tolerance",
        title: "Pointer tolerance",
        summary: "How far you need to nudge your mouse before xdive pauses and hands control straight back to you."
    )

    static let brainConnection = SettingHelpContent(
        id: "settings.brain-connection",
        title: "Brain connection",
        summary: "Address of the local or remote xdive brain WebSocket. Default runs privately on this computer."
    )

    static let autoStartBrain = SettingHelpContent(
        id: "settings.auto-start-brain",
        title: "Start brain automatically",
        summary: "Starts a local brain on this computer using your chosen model and Keychain keys whenever nothing is listening at a local brain URL."
    )

    static let chatgptPlan = SettingHelpContent(
        id: "settings.chatgpt-plan",
        title: "Use my ChatGPT plan",
        summary: ChatGPTPlan.explainer
    )

    static let agentHarnesses = SettingHelpContent(
        id: "settings.agent-harnesses",
        title: "Agent harnesses",
        summary: "Non-invasive local detection across CLI, IDE, and protocol harnesses installed on this computer."
    )

    static let customModels = SettingHelpContent(
        id: "settings.custom-models",
        title: "Custom models",
        summary: "Add Ollama, LM Studio, MLX Local, OpenRouter, Groq, DeepSeek, or any OpenAI-compatible, Anthropic, or Gemini endpoint."
    )

    static let apiKeys = SettingHelpContent(
        id: "settings.api-keys",
        title: "API keys",
        summary: "Keys stay in your macOS login Keychain and are passed only to the local brain's environment — never written to files, logs, or sent over the network."
    )

    static let microphone = SettingHelpContent(
        id: "settings.microphone",
        title: "Microphone",
        summary: "Opens while you hold the push-to-talk shortcut, or stays open while Live is on. Unplugged devices fall back to the system default."
    )

    static let voiceLocal = SettingHelpContent(
        id: "settings.voice-local",
        title: "Voice stays on this computer",
        summary: "Turns your speech into words locally right on this computer so no audio leaves your device. Local speech works with Live streaming (cascaded_duplex) without sending audio off this computer."
    )

    static let voiceLanguage = SettingHelpContent(
        id: "settings.voice-language",
        title: "Spoken language",
        summary: "The language you speak. Used by speech recognition and passed to the model so it reads your requests accurately."
    )

    static let speechRecognition = SettingHelpContent(
        id: "settings.speech-recognition",
        title: "Speech recognition",
        summary: "Pick an on-device model on this computer, or use Cloud transcription when a cloud speech API key is saved."
    )

    static let voiceTransport = SettingHelpContent(
        id: "settings.voice-transport",
        title: "Voice transport adapter",
        summary: "Selects how live audio flows between your mic and agents, loaded directly from transport-adapters.json. Automatic uses local cascaded duplex when voice stays on this computer."
    )

    static let nuanceScorers = SettingHelpContent(
        id: "settings.nuance-scorers",
        title: "Nuance scorers",
        summary: "Fail-closed checks that keep agents quiet when you talk to a camera, livestream audience, or yourself while still remembering what you said."
    )

    static let longHorizonMemory = SettingHelpContent(
        id: "settings.long-horizon-memory",
        title: "Long-term memory",
        summary: "Keeps recent context ready right away, lets you search past conversations on this computer, and archives older sessions privately."
    )

    static let speakReplies = SettingHelpContent(
        id: "settings.speak-replies",
        title: "Speak replies",
        summary: "Answers are always written on screen. Turn this on to read replies out loud too."
    )

    static let soundEffects = SettingHelpContent(
        id: "settings.sound-effects",
        title: "Sound effects",
        summary: "Short audio cues when replies, decisions, peer updates, or stickers arrive. Pick a built-in pack, add your own audio files, and choose when cues play."
    )

    static let voiceEngine = SettingHelpContent(
        id: "settings.voice-engine",
        title: "Voice engine",
        summary: "Choose whether spoken replies are generated locally on this computer for free, or streamed from OpenAI using your API key."
    )

    static let shortcuts = SettingHelpContent(
        id: "settings.shortcuts",
        title: "Keyboard shortcuts",
        summary: "Press Esc twice anytime to stop everything — that emergency stop cannot be changed. Shortcuts macOS reserves (Spotlight, screenshots, app switching) are automatically refused."
    )

    static let shareScope = SettingHelpContent(
        id: "settings.share-scope",
        title: "What leaves this computer",
        summary: "Whole screen lets agents help across any open window. Private mode shares only one chosen app and blacks out everything else."
    )

    static let modelSeesXdive = SettingHelpContent(
        id: "settings.model-sees-xdive",
        title: "Let the model see xdive",
        summary: "Turn this off to hide the buddy, floating pills, and popover from screenshots sent to the model."
    )

    static let localMemory = SettingHelpContent(
        id: "settings.local-memory",
        title: "Local memory",
        summary: "Saves a short summary of your recent tasks and preferences in ~/.xdive/memory.json (readable only by you) so you don't have to repeat yourself."
    )

    static let appNotes = SettingHelpContent(
        id: "settings.app-notes",
        title: "Notes for one app",
        summary: "Instructions the model follows in one app only (such as how to sign emails). Sent only while that app is active, and never disables safety confirmations."
    )

    static let diagnosticReport = SettingHelpContent(
        id: "settings.diagnostic-report",
        title: "Diagnostic report",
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
    static let sidebarMinWidth: CGFloat = 212
    static let sidebarIdealWidth: CGFloat = 224
    static let sidebarMaxWidth: CGFloat = 244
    /// Concentric sidebar row geometry:
    /// `22pt` icon tile (`r = 6pt`) with equal `4pt` leading/vertical corner inset (`px == py == 4`)
    /// inside a `10pt` row (`concentricOuter(inner: 6, inset: 4) == 10`), which itself sits `8pt`
    /// inside macOS 26 Tahoe's `18pt` floating sidebar (`26 - 8 = 18`, `18 - 8 = 10`).
    static let sidebarIconSize: CGFloat = 22
    static let sidebarIconCornerRadius: CGFloat = SettingsSidebarIconTile.cornerRadius(for: sidebarIconSize)
    static let sidebarRowCornerInset: CGFloat = 4
    static let sidebarRowTrailingPadding: CGFloat = 8
    static let sidebarRowCornerRadius: CGFloat = Theme.Radius.concentricOuter(
        inner: sidebarIconCornerRadius,
        inset: sidebarRowCornerInset
    )
    /// Equal leading & vertical inset around the sidebar profile orb slot (`px == py == 5`).
    static let sidebarProfileRowCornerInset: CGFloat = 5
    static let windowWidth: CGFloat = 820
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

@MainActor
final class SettingsNavigationState: ObservableObject {
    @Published var selectedPane: SettingsView.Pane
    @Published var harnessKindFilter: String?

    init(selectedPane: SettingsView.Pane = .general, harnessKindFilter: String? = nil) {
        self.selectedPane = selectedPane
        self.harnessKindFilter = harnessKindFilter
    }

    func navigate(to pane: SettingsView.Pane, harnessKindFilter: String? = nil) {
        self.selectedPane = pane
        self.harnessKindFilter = harnessKindFilter
    }
}

/// Settings: Native macOS 26 Liquid Glass `NavigationSplitView` sidebar + unified
/// `SettingsGroupCard` / `SettingsRow` panes with pixel-exact right-edge alignment.
struct SettingsView: View {
    enum Pane: String, CaseIterable, Identifiable {
        case general = "General"
        case layers = "Layers"
        case sharing = "Sharing"
        case history = "History"
        case profiles = "Profiles"
        case voice = "Voice"
        case harnesses = "Harnesses"
        case models = "Models"
        case safety = "Safety"
        case shortcuts = "Shortcuts"
        case privacy = "Privacy"
        case about = "About"

        var id: String { rawValue }

        var iconSymbol: String {
            switch self {
            case .general: return "gearshape.fill"
            case .layers: return "square.3.layers.3d"
            case .sharing: return "rectangle.on.rectangle"
            case .history: return "clock.arrow.circlepath"
            case .profiles: return "person.crop.circle.fill"
            case .voice: return "mic.fill"
            case .harnesses: return "square.stack.3d.up"
            case .models: return "cpu"
            case .safety: return "shield.fill"
            case .shortcuts: return "command"
            case .privacy: return "lock.fill"
            case .about: return "info.circle.fill"
            }
        }

        var badgeTone: TactileIconBadge.Tone {
            switch self {
            case .general: return .graphite
            case .layers: return .cobalt
            case .sharing: return .emerald
            case .history: return .teal
            case .profiles: return .cobalt
            case .voice: return .crimson
            case .harnesses: return .indigo
            case .models: return .indigo
            case .safety: return .amber
            case .shortcuts: return .slate
            case .privacy: return .emerald
            case .about: return .graphite
            }
        }

        /// Concise 1-line Grade-5 plain-English subtitle rendered under the centered Hero Header.
        var subtitle: String {
            switch self {
            case .general: return "Appearance, avatars, and how xdive behaves on this computer."
            case .layers: return "Switch, solo, and organize live layers on screen."
            case .sharing: return "Share your screen, displays, apps, or layers with granular access."
            case .history: return "Recent tasks, steps, and timings from this computer."
            case .profiles: return "Voiceprint, face, silent speech, and custom gestures."
            case .voice: return "Microphone, on-device speech, and spoken replies."
            case .harnesses: return "Connected harnesses, streaming engines, custom adapters, and context pointers."
            case .models: return "Providers, custom models, harnesses, and agent names."
            case .safety: return "Confirmations, emergency stop, and direct control."
            case .shortcuts: return "Hotkeys for talking, typing, and stopping everything."
            case .privacy: return "Screen sharing scope, local memory, and permissions."
            case .about: return "Version, membership card, and diagnostics."
            }
        }

        /// Plain-language search terms matched by the sidebar filter.
        var searchKeywords: [String] {
            switch self {
            case .general:
                return ["general", "appearance", "screen look", "screen looks", "palette", "color", "theme", "trillion", "midnight", "dreamcut", "ocean", "forest", "sunset", "lavender", "slate", "avatar", "avatars", "dimensional", "globs", "characters", "custom", "create your own", "pack", "notion", "geometric", "shapes", "vrm", "3d", "seed-san", "input mode", "speed", "floating", "voice orb", "orb", "pill", "buddy", "cursor", "drawing", "startup", "login", "updates", "onboarding", "tour"]
            case .layers:
                return ["layers", "space layers", "solo", "hide", "show", "canvas", "stack", "nest", "drawing toolbar"]
            case .sharing:
                return ["sharing", "share screen", "screen share", "viewer link", "join", "collaborate"]
            case .history:
                return ["history", "tasks", "runs", "log", "logs", "recent", "replay", "timing", "conversations"]
            case .profiles:
                return ["profiles", "profile", "nickname", "voice signature", "face", "face review", "camera", "silent speech", "gestures", "biometrics", "account", "person", "triggers", "chimes", "sound", "schedules", "dnd", "do not disturb", "out of office"]
            case .voice:
                return ["voice", "microphone", "speech", "whisper", "language", "tts", "spoken", "replies", "rate", "local", "transport", "adapter", "cascaded", "duplex", "nuance", "scorer", "livestream", "obs", "camera", "quiet", "sound effects", "sound cues", "sound pack", "crisp glass", "soft tactile", "retro synth", "audio cue", "chime"]
            case .harnesses:
                return ["harnesses", "harness", "adapters", "adapter", "custom", "mcp", "acp", "uhp", "a2a", "streaming", "turn", "catalog", "pack", "import", "context", "pointers", "claude", "codex", "cursor", "antigravity", "t3", "vscode"]
            case .models:
                return ["models", "model", "provider", "openai", "claude", "anthropic", "gemini", "ollama", "lm studio", "mlx", "byo", "api key", "keychain", "chatgpt", "brain"]
            case .safety:
                return ["safety", "confirm", "risky", "countdown", "drive", "esc", "stop", "pointer tolerance", "permissions", "auto", "auto-approve", "auto approve", "ask", "off", "spend", "budget", "cap"]
            case .shortcuts:
                return ["shortcuts", "keys", "hotkey", "push to talk", "command box", "stop"]
            case .privacy:
                return ["privacy", "private mode", "screen", "memory", "fts5", "3-tier", "long-horizon", "long-term", "recall", "quiet turns", "notes", "permissions", "accessibility", "recording", "camera", "camera permission"]
            case .about:
                return ["about", "version", "diagnostic", "report", "support", "membership"]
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

    @ObservedObject var state: AppState
    @ObservedObject private var navigationState: SettingsNavigationState
    @ViewState var pane: Pane?
    @ViewState var paneHistory: SettingsPaneHistory
    @ViewState private var showCompactToolbarTitle = false
    @ViewState var sidebarSearch = ""
    @StateObject var mic = MicrophonePermission()
    @StateObject var appNotes = AppNotesModel()
    @StateObject private var capabilities = CapabilitiesSettingsStore()
    @StateObject private var sidebarProfileController: ProfileSetupController
    @ViewState private var serverVoices: [VoiceChoice] = []
    @ViewState var reportNote: String?
    @ViewState var noteApp = ""
    @ViewState var noteText = ""
    /// The app whose notes Remove is about to delete (asks first).
    @ViewState var removeNotesApp: String?
    @ViewState private var showingMembershipCard = false
    @ViewState var keyDraft = KeychainDraft()
    @ViewState var keyAccount = "OPENAI_API_KEY"
    @ViewState var microphoneList: [AudioInputDevice] = []
    @ViewState var memoryContents = MemoryStore.Contents()
    @ViewState private var showingMemoryItems = false
    @ViewState private var showingAdvancedBrain = false
    @ViewState private var editingCustomModel = false
    @ViewState private var customModelDraft = ""

    init(
        state: AppState,
        initialPane: Pane = .general,
        navigation: SettingsNavigationState? = nil
    ) {
        self.state = state
        let resolvedPane = navigation?.selectedPane ?? initialPane
        self.navigationState = navigation ?? SettingsNavigationState(selectedPane: resolvedPane)
        _pane = ViewState(initialValue: resolvedPane)
        _paneHistory = ViewState(initialValue: SettingsPaneHistory(initial: resolvedPane))
        _sidebarProfileController = StateObject(wrappedValue: ProfileSetupController(appState: state))
    }

    private var activePane: Pane { pane ?? .general }

    private func selectPane(_ next: Pane) {
        withAnimation(Theme.Motion.snappy) {
            pane = next
            paneHistory.visit(next)
            showCompactToolbarTitle = false
        }
        if navigationState.selectedPane != next {
            navigationState.selectedPane = next
        }
    }

    private func navigateBack() {
        guard let previous = paneHistory.goBack() else { return }
        withAnimation(Theme.Motion.snappy) {
            pane = previous
            showCompactToolbarTitle = false
        }
        if navigationState.selectedPane != previous {
            navigationState.selectedPane = previous
        }
    }

    private func navigateForward() {
        guard let next = paneHistory.goForward() else { return }
        withAnimation(Theme.Motion.snappy) {
            pane = next
            showCompactToolbarTitle = false
        }
        if navigationState.selectedPane != next {
            navigationState.selectedPane = next
        }
    }

    private func handleCompactTitleChange(_ collapsed: Bool) {
        guard showCompactToolbarTitle != collapsed else { return }
        withAnimation(Theme.Motion.snappy) {
            showCompactToolbarTitle = collapsed
        }
    }

    private var compactToolbarTitleView: some View {
        Text(activePane.rawValue)
            .font(.system(size: 15, weight: .semibold))
            .foregroundStyle(P.ink)
            .lineLimit(1)
            .padding(.leading, 4)
            .opacity(showCompactToolbarTitle ? 1 : 0)
            .scaleEffect(showCompactToolbarTitle ? 1.0 : 0.96, anchor: .leading)
            .offset(y: showCompactToolbarTitle ? 0 : 4)
            .animation(Theme.Motion.snappy, value: showCompactToolbarTitle)
            .accessibilityHidden(!showCompactToolbarTitle)
    }

    private var activeProfileDisplayName: String {
        let trimmed = state.activeProfileName.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "Primary Profile" : trimmed
    }

    static func sidebarProfileSummary(from live: PersonProfileSummary?, fallbackName: String) -> PersonProfileSummary {
        if let live {
            return live
        }
        return PersonProfileSummary(
            id: "human:\(fallbackName.lowercased().replacingOccurrences(of: " ", with: "-"))",
            name: fallbackName,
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

    static func audioFormatLabel(for state: AppState) -> String {
        let fmt = PCMConverter.outputFormat
        let khz = Int((fmt.sampleRate / 1000.0).rounded())
        let channels = fmt.channelCount == 1 ? "mono" : "\(fmt.channelCount) ch"
        if state.companion.microphoneUID != nil || state.voiceOn {
            return "\(khz) kHz \(channels) · Live mic stream"
        }
        return "Live mic stream"
    }

    var sidebarProfileSummary: PersonProfileSummary {
        Self.sidebarProfileSummary(
            from: sidebarProfileController.activeProfile,
            fallbackName: activeProfileDisplayName
        )
    }

    private var filteredPanes: [Pane] {
        Pane.matching(sidebarSearch)
    }

    @ViewState private var hoveredSidebarPane: Pane?
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let _ = state.screenLookRevision
        let isDark = colorScheme == .dark
        NavigationSplitView {
            List {
                Section {
                    ScreenLookSearchField(
                        prompt: "Search settings",
                        text: $sidebarSearch,
                        onSubmit: {
                            if let first = filteredPanes.first {
                                selectPane(first)
                            }
                        }
                    )
                    .listRowInsets(EdgeInsets(top: 2, leading: 0, bottom: 6, trailing: 0))
                    .listRowBackground(Color.clear)
                }

                if sidebarSearch.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    Section {
                        Button {
                            selectPane(.profiles)
                        } label: {
                            HStack(spacing: 10) {
                                PersonalSignatureOrb(profile: sidebarProfileSummary, size: 30)
                                    .padding(2)
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(sidebarProfileSummary.name)
                                        .font(.system(size: 12.5, weight: .semibold))
                                        .foregroundStyle(P.ink)
                                        .lineLimit(1)
                                    Text(sidebarProfileSummary.active ? "Active profile" : "Not enrolled")
                                        .font(.system(size: 10.5))
                                        .foregroundStyle(P.ink3)
                                        .lineLimit(1)
                                }
                                Spacer(minLength: 4)
                                Image(systemName: "chevron.right")
                                    .font(.system(size: 9.5, weight: .semibold))
                                    .foregroundStyle(P.ink3)
                            }
                            .padding(.leading, SettingsMetrics.sidebarProfileRowCornerInset)
                            .padding(.vertical, SettingsMetrics.sidebarProfileRowCornerInset)
                            .padding(.trailing, SettingsMetrics.sidebarRowTrailingPadding)
                            .background(
                                RoundedRectangle(cornerRadius: SettingsMetrics.sidebarRowCornerRadius, style: .continuous)
                                    .fill(activePane == .profiles
                                        ? (isDark ? Color.white.opacity(0.10) : Color.black.opacity(0.065))
                                        : Color.clear)
                            )
                            .contentShape(RoundedRectangle(cornerRadius: SettingsMetrics.sidebarRowCornerRadius, style: .continuous))
                        }
                        .buttonStyle(.plain)
                        .listRowInsets(EdgeInsets(top: 2, leading: 0, bottom: 4, trailing: 0))
                        .listRowBackground(Color.clear)
                        .accessibilityLabel("\(sidebarProfileSummary.active ? "Active profile" : "Profile"): \(sidebarProfileSummary.name). Open Profiles settings.")
                    }
                    .task {
                        await sidebarProfileController.refresh()
                    }
                }

                if filteredPanes.isEmpty {
                    VStack(spacing: 6) {
                        Text("No matching settings")
                            .font(T.callout)
                            .foregroundStyle(P.ink3)
                        Button("Clear search") { sidebarSearch = "" }
                            .buttonStyle(LinkButton(color: P.ink2))
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 16)
                    .listRowBackground(Color.clear)
                } else {
                    Section {
                        ForEach(filteredPanes) { p in
                            let isSelected = activePane == p
                            let isHovered = hoveredSidebarPane == p
                            Button {
                                selectPane(p)
                            } label: {
                                HStack(spacing: 9) {
                                    SettingsSidebarIconTile(
                                        symbol: p.iconSymbol,
                                        selected: isSelected,
                                        size: SettingsMetrics.sidebarIconSize
                                    )
                                    Text(p.rawValue)
                                        .font(.system(size: 13, weight: isSelected ? .semibold : .regular))
                                        .foregroundStyle(isSelected ? P.ink : P.ink2)
                                        .lineLimit(1)
                                    Spacer(minLength: 0)
                                }
                                .padding(.leading, SettingsMetrics.sidebarRowCornerInset)
                                .padding(.vertical, SettingsMetrics.sidebarRowCornerInset)
                                .padding(.trailing, SettingsMetrics.sidebarRowTrailingPadding)
                                .background(
                                    RoundedRectangle(cornerRadius: SettingsMetrics.sidebarRowCornerRadius, style: .continuous)
                                        .fill(
                                            isSelected
                                                ? (isDark ? Color.white.opacity(0.10) : Color.black.opacity(0.065))
                                                : (isHovered ? (isDark ? Color.white.opacity(0.05) : Color.black.opacity(0.035)) : Color.clear)
                                        )
                                )
                                .contentShape(RoundedRectangle(cornerRadius: SettingsMetrics.sidebarRowCornerRadius, style: .continuous))
                            }
                            .buttonStyle(.plain)
                            .onHover { over in
                                hoveredSidebarPane = over ? p : (hoveredSidebarPane == p ? nil : hoveredSidebarPane)
                            }
                            .listRowInsets(EdgeInsets(top: 1, leading: 0, bottom: 1, trailing: 0))
                            .listRowBackground(Color.clear)
                            .accessibilityAddTraits(isSelected ? .isSelected : [])
                        }
                    }
                }
            }
            .listStyle(.sidebar)
            .toolbar(removing: .sidebarToggle)
            .navigationSplitViewColumnWidth(
                min: SettingsMetrics.sidebarMinWidth,
                ideal: SettingsMetrics.sidebarIdealWidth,
                max: SettingsMetrics.sidebarMaxWidth
            )
        } detail: {
            detailContent(for: activePane, onCompactTitleChange: handleCompactTitleChange)
                .id(activePane)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .toggleStyle(CanopySwitch())
        }
        .onAppear {
            capabilities.transport = { [weak state] payload in
                guard let state else { return [:] }
                return try await state.controlSocketSend(state.controlSocketPath, payload, 4.0)
            }
        }
        .onChange(of: navigationState.selectedPane) { _, next in
            if next != activePane {
                selectPane(next)
            }
        }
        .navigationSplitViewStyle(.balanced)
        .navigationTitle("")
        .toolbarBackground(.hidden, for: .windowToolbar)
        .toolbar {
            ToolbarItemGroup(placement: .navigation) {
                Button(action: navigateBack) {
                    Image(systemName: "chevron.left")
                        .font(.system(size: 12, weight: .semibold))
                }
                .disabled(!paneHistory.canGoBack)
                .help("Back")
                .accessibilityLabel("Back")

                Button(action: navigateForward) {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 12, weight: .semibold))
                }
                .disabled(!paneHistory.canGoForward)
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
            minWidth: 740,
            idealWidth: SettingsMetrics.windowWidth,
            minHeight: 520,
            idealHeight: SettingsMetrics.windowHeight
        )
        .settingHelpPopoverOverlay()
    }

    @ViewBuilder
    func detailContent(
        for selectedPane: Pane,
        onCompactTitleChange: ((Bool) -> Void)? = nil
    ) -> some View {
        switch selectedPane {
        case .general: general(onCompactTitleChange: onCompactTitleChange)
        case .layers: SpaceLayersView(state: state, onCompactTitleChange: onCompactTitleChange)
        case .sharing: LiveSurfaceShareView(state: state, onCompactTitleChange: onCompactTitleChange)
        case .history: SettingsHistoryPane(state: state, onCompactTitleChange: onCompactTitleChange)
        case .profiles: ProfileSetupView(state: state, onCompactTitleChange: onCompactTitleChange)
        case .voice: voice(onCompactTitleChange: onCompactTitleChange)
        case .harnesses:
            SettingsHarnessesPane(
                state: state,
                navigation: navigationState,
                onCompactTitleChange: onCompactTitleChange
            )
        case .models: models(onCompactTitleChange: onCompactTitleChange)
        case .safety: safety(onCompactTitleChange: onCompactTitleChange)
        case .shortcuts: shortcuts(onCompactTitleChange: onCompactTitleChange)
        case .privacy: privacy(onCompactTitleChange: onCompactTitleChange)
        case .about: about(onCompactTitleChange: onCompactTitleChange)
        }
    }

    // MARK: - General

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

    func general(onCompactTitleChange: ((Bool) -> Void)? = nil) -> some View {
        SettingsPaneScroll(pane: .general, onCompactTitleChange: onCompactTitleChange) {
            VStack(alignment: .leading, spacing: Theme.Space.s8) {
                Text("Appearance")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(P.ink3)
                    .padding(.horizontal, Theme.Space.s4)

                SettingsGroupCard {
                    SettingsRow(title: "Theme") {
                        SettingsSegmentedControl(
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

                AvatarStylePickerRow()
            }

            SettingsSection(title: "Behavior") {
                SettingsRow(
                    title: "Input mode",
                    help: SettingsHelpCatalog.inputMode
                ) {
                    ModeSegments(mode: $state.mode, driveAllowed: state.driveConsent)
                        .frame(width: 296)
                }

                SettingsRow(
                    title: "Action speed",
                    help: SettingsHelpCatalog.actionSpeed
                ) {
                    SettingsSegmentedControl(
                        selection: Binding(
                            get: { ActionSpeedPreset(speed: state.speed) },
                            set: { state.speed = $0.speedValue }
                        ),
                        options: [
                            (.careful, "Careful"),
                            (.normal, "Normal"),
                            (.fast, "Fast"),
                        ],
                        accessibilityLabel: "Action speed"
                    )
                    .frame(width: 216)
                }

                SettingsToggleRow(
                    title: "Floating voice orb",
                    help: SettingsHelpCatalog.floatingVoiceOrb,
                    isOn: $state.showFloatingVoiceOrb
                )

                SettingsToggleRow(
                    title: "Follow my cursor when idle",
                    help: SettingsHelpCatalog.followCursor,
                    isOn: $state.followCursor
                )

                SettingsRow(title: "Listening pill position") {
                    Button("Reset to default") { state.resetFloatingPillPosition() }
                        .buttonStyle(SecondaryButton())
                        .disabled(!state.hasCustomFloatingPillOffset)
                        .accessibilityHint("Moves the floating listening pill back to its default screen position.")
                }
            }

            SettingsSection(title: "Drawing on screen") {
                SettingsToggleRow(
                    title: "Let xdive draw on my screen",
                    help: SettingsHelpCatalog.drawingOn,
                    isOn: $state.drawingOn
                )

                SettingsToggleRow(
                    title: "Let the model see its drawings",
                    help: SettingsHelpCatalog.modelSeesDrawings,
                    isOn: $state.drawingsVisible
                )

                SettingsRow(
                    title: "Pointer speed",
                    help: SettingsHelpCatalog.pointerSpeed
                ) {
                    SettingsSegmentedControl(
                        selection: $state.cursorSpeed,
                        options: [
                            (Theme.Buddy.Speed.slow, "Slow"),
                            (Theme.Buddy.Speed.normal, "Normal"),
                            (Theme.Buddy.Speed.fast, "Fast"),
                        ],
                        accessibilityLabel: "Pointer speed"
                    )
                    .frame(width: 216)
                }
            }

            startupSection

            SettingsSection(title: "Setup") {
                SettingsRow(title: "Onboarding") {
                    Button("Run again") { state.runOnboarding() }
                        .buttonStyle(SecondaryButton())
                        .accessibilityHint("Opens the first-run setup from the start. Your settings and consent stay.")
                }
                SettingsRow(title: "Guided tour", subtitle: state.momentTourNote) {
                    HStack(spacing: 8) {
                        Button("Walk me through this") {
                            Task { await state.startMomentTour() }
                        }
                        .buttonStyle(SecondaryButton())
                        .disabled(state.isStartingMomentTour)
                        .accessibilityHint("Builds a live walkthrough tailored to what is on your screen right now.")

                        Button("Start tour") { state.openInteractiveGuide() }
                            .buttonStyle(SecondaryButton())
                            .accessibilityHint("Starts the interactive guided walkthrough.")
                    }
                }
            }
        }
    }

    // MARK: - Safety

    func safety(onCompactTitleChange: ((Bool) -> Void)? = nil) -> some View {
        SettingsPaneScroll(pane: .safety, onCompactTitleChange: onCompactTitleChange) {
            SettingsSection(title: "Confirmations") {
                SettingsToggleRow(
                    title: "Ask before risky actions",
                    help: SettingsHelpCatalog.confirmRisky,
                    isOn: $state.confirmRisky
                )

                SettingsRow(
                    title: "Countdown",
                    help: SettingsHelpCatalog.countdown
                ) {
                    SettingsStepperControl(
                        value: $state.countdown,
                        range: 1...10,
                        valueText: "\(state.countdown) s",
                        accessibilityLabel: "Confirmation countdown"
                    )
                }
            }

            SettingsSection(title: "Direct control") {
                SettingsToggleRow(
                    title: "Allow Drive mode",
                    help: SettingsHelpCatalog.allowDrive,
                    isOn: $state.driveConsent
                )

                SettingsRow(title: "Emergency stop") {
                    HStack(spacing: 8) {
                        Text("Always on")
                            .font(T.caption)
                            .foregroundStyle(P.ink3)
                        Keycap(text: "Esc Esc")
                    }
                }

                SettingsRow(
                    title: "Pointer tolerance",
                    help: SettingsHelpCatalog.pointerTolerance
                ) {
                    SettingsSegmentedControl(
                        selection: $state.pointerTolerance,
                        options: PointerTolerance.allCases.map { ($0, $0.title) },
                        accessibilityLabel: "Pointer tolerance"
                    )
                    .frame(width: 216)
                }
            }

            PermissionsAndSpendSettingsSection(store: state.permissionsAndSpend)
        }
    }

    // MARK: - Your AI & Models

    /// Real selectable model choices per provider (from `ModelPicks.shared` + curated provider defaults),
    /// so normal users pick from a clean dropdown instead of typing cryptic raw model IDs.
    static func modelChoices(for providerName: String, currentModel: String, picks: ModelPicks = .shared) -> [String] {
        let provider = BrainLaunch.provider(named: providerName)
        var list: [String] = []
        func add(_ id: String?) {
            guard let raw = id?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else { return }
            if !list.contains(raw) { list.append(raw) }
        }

        // 1. Measured benchmark picks for this vendor first
        if let vp = picks.providers[provider.vendor] {
            add(vp.bestOverall?.model)
            add(vp.bestValue?.model)
            add(vp.bestLocal?.model)
        }
        for row in picks.models where row.provider == provider.vendor {
            add(row.model)
        }

        // 2. Provider default + curated real options
        add(provider.defaultModel)
        switch provider.vendor {
        case "openai":
            ["gpt-6-luna", "gpt-5.4", "gpt-5.4-mini", "gpt-4.1", "gpt-4.1-mini"].forEach(add)
        case "anthropic":
            ["claude-haiku-5-5", "claude-sonnet-4-6", "claude-opus-4-6"].forEach(add)
        case "openrouter":
            ["anthropic/claude-haiku-5.5", "anthropic/claude-sonnet-4.6", "openai/gpt-5.4-mini", "google/gemini-3.1-flash-lite"].forEach(add)
        case "gemini":
            ["gemini-3.1-flash-lite", "gemini-2.5-pro", "gemini-2.5-flash"].forEach(add)
        case "deepseek":
            ["deepseek-flash", "deepseek-chat", "deepseek-reasoner"].forEach(add)
        case "ollama":
            ["qwen3-vl:4b-instruct", "qwen3-vl:8b-instruct", "llama3.2-vision:11b", "gemma3:12b"].forEach(add)
        case "chatgpt":
            ["default"].forEach(add)
        default:
            break
        }

        // 3. Preserve any custom/current model the user already has selected
        add(currentModel)
        return list
    }

    private static let customModelTag = "__xdive_custom_model__"

    var yourAISection: some View {
        let choices = Self.modelChoices(for: state.provider, currentModel: state.model)
        let modelSelection = Binding<String>(
            get: { editingCustomModel ? Self.customModelTag : state.model },
            set: { picked in
                if picked == Self.customModelTag {
                    customModelDraft = state.model
                    editingCustomModel = true
                } else {
                    editingCustomModel = false
                    state.model = picked
                    state.brainSettingsChanged()
                }
            }
        )

        let providerOptions = BrainLaunch.providers.map {
            ScreenLookDropdownOption(value: $0.name, label: $0.name)
        }
        let modelOptions: [ScreenLookDropdownOption<String>] = choices.map {
            ScreenLookDropdownOption(value: $0, label: $0)
        } + [
            ScreenLookDropdownOption(value: Self.customModelTag, label: "Custom…", symbol: "slider.horizontal.3", isDividerBefore: true)
        ]

        return SettingsSection(title: "Optional model") {
            let six = state.sixSurfaceSnapshot
            let modelSubtitle: String = "\(state.provider) / \(state.model)"
            SettingsRow(
                title: "Connection",
                subtitle: modelSubtitle
            ) {
                HStack(spacing: 8) {
                    if six.speakerVerified, let speaker = six.speakerName, !speaker.isEmpty {
                        HStack(spacing: 4) {
                            Circle()
                                .fill(P.landed)
                                .frame(width: 5, height: 5)
                            Text("Verified: \(speaker)")
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(P.ink2)
                        }
                        .padding(.horizontal, 8)
                        .frame(height: 22)
                        .background(
                            RoundedRectangle(cornerRadius: Theme.Radius.chip, style: .continuous)
                                .fill(P.landedSoft)
                        )
                    } else if six.heardVoiceActive {
                        HStack(spacing: 4) {
                            Image(systemName: "waveform")
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(P.canopy)
                            Text("Heard")
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(P.ink2)
                        }
                        .padding(.horizontal, 8)
                        .frame(height: 22)
                        .background(
                            RoundedRectangle(cornerRadius: Theme.Radius.chip, style: .continuous)
                                .fill(P.glassWell)
                        )
                    }

                    HStack(spacing: 5) {
                        statusDot
                        Text(six.settingsStatusText)
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(P.ink2)
                            .lineLimit(1)
                    }
                }
            }
            SettingsRow(title: "Provider") {
                HStack(spacing: 8) {
                    ProviderLogoView(provider: state.provider, size: 16)
                    ScreenLookDropdown(
                        selection: Binding(get: { state.provider }, set: { name in
                            editingCustomModel = false
                            state.provider = name
                            let nextModel = ModelChoice.preselectedModel(provider: name)
                            state.model = nextModel
                            state.brainSettingsChanged()
                        }),
                        options: providerOptions,
                        placeholder: "Choose provider",
                        minWidth: 140,
                        maxWidth: 210,
                        accessibilityLabel: "Provider"
                    )
                }
            }

            SettingsRow(title: "Model") {
                ScreenLookDropdown(
                    selection: modelSelection,
                    options: modelOptions,
                    placeholder: "Choose model",
                    minWidth: 170,
                    maxWidth: 240,
                    popoverMinWidth: 230,
                    accessibilityLabel: "Model"
                )
            }

            if editingCustomModel {
                SettingsRow(title: "Custom model ID") {
                    HStack(spacing: 8) {
                        ScreenLookTextField(placeholder: "Model ID", text: $customModelDraft, monospaced: true) {
                            applyCustomModelDraft()
                        }
                        .frame(width: 180)
                        Button("Apply") { applyCustomModelDraft() }
                            .buttonStyle(PrimaryButton())
                            .disabled(customModelDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        Button("Cancel") { editingCustomModel = false }
                            .buttonStyle(SecondaryButton())
                    }
                }
            }

            SettingsRow(
                title: "Status",
                subtitle: state.status != .connected ? state.brainNote : nil
            ) {
                HStack(spacing: 8) {
                    statusDot
                    if case .unreachable = state.status {
                        Button("Retry") { state.connect() }
                            .buttonStyle(SecondaryButton())
                    }
                }
            }

            ChatGPTPlanRow(state: state)
        }
    }

    private func applyCustomModelDraft() {
        let trimmed = customModelDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        state.model = trimmed
        editingCustomModel = false
        state.brainSettingsChanged()
    }

    var advancedBrainSection: some View {
        SettingsSection(title: "Advanced") {
            SettingsRow(
                title: "Connection & local engine",
                subtitle: showingAdvancedBrain ? nil : "Local endpoint and automatic startup",
                help: SettingsHelpCatalog.brainConnection
            ) {
                Button(showingAdvancedBrain ? "Hide" : "Show") {
                    withAnimation(Theme.Motion.snappy) { showingAdvancedBrain.toggle() }
                }
                .buttonStyle(SecondaryButton())
            }

            if showingAdvancedBrain {
                SettingsRow(
                    title: "Endpoint URL",
                    subtitle: state.brainNote,
                    help: SettingsHelpCatalog.brainConnection
                ) {
                    ScreenLookTextField(placeholder: "http://127.0.0.1:8765", text: $state.brainURL, monospaced: true)
                        .frame(width: 220)
                        .accessibilityLabel("Endpoint URL")
                }

                SettingsToggleRow(
                    title: "Start engine automatically",
                    help: SettingsHelpCatalog.autoStartBrain,
                    isOn: $state.autoStartBrain
                )
            }
        }
    }

    var statusDot: some View {
        let (text, color): (String, Color) = {
            switch state.status {
            case .connected: return ("Connected", P.landed)
            case .connecting: return ("Connecting", P.hold)
            case .unreachable: return ("Offline", P.cutaway)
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

    func models(onCompactTitleChange: ((Bool) -> Void)? = nil) -> some View {
        SettingsPaneScroll(pane: .models, onCompactTitleChange: onCompactTitleChange) {
            yourAISection
            HarnessesAndBYOModelsSection()
            SettingsSection(title: "API keys") {
                SettingsRow(
                    title: "Key",
                    help: SettingsHelpCatalog.apiKeys
                ) {
                    ScreenLookDropdown(
                        selection: $keyAccount,
                        options: BrainLaunch.keyAccounts.map {
                            ScreenLookDropdownOption(value: $0, label: $0, symbol: "key")
                        },
                        placeholder: "Choose key",
                        minWidth: 180,
                        maxWidth: 236,
                        popoverMinWidth: 236,
                        accessibilityLabel: "Key"
                    )
                    .onChange(of: keyAccount) { _, _ in
                        keyDraft = KeychainDraft()
                    }
                }
                if KeychainStore.has(account: keyAccount) && !keyDraft.replacing {
                    SettingsRow(title: "Keychain status") {
                        HStack(spacing: 8) {
                            Text("Saved")
                                .font(T.caption)
                                .foregroundStyle(P.landed)
                            Button("Replace") { keyDraft.beginReplacement() }
                                .buttonStyle(SecondaryButton())
                        }
                    }
                } else {
                    SettingsRow(
                        title: "Key value",
                        subtitle: keyDraft.saveFailed ? "Could not save to Keychain. Try again." : nil,
                        subtitleColor: P.cutaway
                    ) {
                        HStack(spacing: 8) {
                            ScreenLookTextField(placeholder: "Paste API key", text: $keyDraft.value, isSecure: true)
                                .frame(width: 190)
                                .accessibilityLabel("API key value")
                            Button("Save") {
                                if keyDraft.save(using: { KeychainStore.save($0, account: keyAccount) }) {
                                    state.keySaved(account: keyAccount)
                                }
                            }
                            .buttonStyle(PrimaryButton())
                            .disabled(!keyDraft.canSave)
                        }
                    }
                }
            }
            advancedBrainSection
        }
    }

    // MARK: - Privacy

    func privacy(onCompactTitleChange: ((Bool) -> Void)? = nil) -> some View {
        SettingsPaneScroll(pane: .privacy, onCompactTitleChange: onCompactTitleChange) {
            SettingsSection(title: "Screen sharing") {
                SettingsRow(
                    title: "Share",
                    subtitle: state.sendingText,
                    help: SettingsHelpCatalog.shareScope
                ) {
                    SettingsSegmentedControl(
                        selection: $state.captureMode,
                        options: [
                            (CaptureMode.screen, "Whole screen"),
                            (CaptureMode.app, "One app"),
                        ],
                        accessibilityLabel: "Share scope"
                    )
                    .frame(width: 216)
                }

                if state.captureMode == .app {
                    SettingsRow(title: "App to share") {
                        ScreenLookDropdown(
                            selection: $state.privateApp,
                            options: [ScreenLookDropdownOption(value: "", label: "Pick an app")] + Self.appChoices(state.privateApp).map {
                                ScreenLookDropdownOption(value: $0, label: $0, symbol: "macwindow")
                            },
                            placeholder: "Pick an app",
                            minWidth: 160,
                            maxWidth: 224,
                            accessibilityLabel: "App to share"
                        )
                    }
                }

                SettingsToggleRow(
                    title: "Let the model see xdive",
                    help: SettingsHelpCatalog.modelSeesXdive,
                    isOn: $state.letModelSeeXdive
                )
            }

            memorySection
            appNotesSection

            SettingsSection(title: "Permissions") {
                let granted = state.currentPermissions()
                permissionRow("Screen Recording", granted.screenRecordingWorks) {
                    PermissionsModel.open("Privacy_ScreenCapture")
                }
                permissionRow(
                    ControlPermission.name(),
                    granted.accessibility,
                    subtitle: InputReadiness.staleGrantNote(granted) ?? ControlPermission.note()
                ) {
                    PermissionsModel.open("Privacy_Accessibility")
                }
                permissionRow(
                    "Microphone",
                    mic.status == .authorized,
                    button: mic.status == .notDetermined ? "Allow" : "Open"
                ) {
                    Task { await mic.resolve { PermissionsModel.open("Privacy_Microphone") } }
                }
                .disabled(mic.requesting)
                .onAppear { mic.refresh() }
                .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
                    mic.refresh()
                }
                permissionRow(
                    "Camera",
                    AVCaptureDevice.authorizationStatus(for: .video) == .authorized,
                    subtitle: "Used for eye gaze, blinks, and face calibration"
                ) {
                    PermissionsModel.open("Privacy_Camera")
                }
            }
        }
    }

    /// Running apps for the Private mode picker, keeping the saved one listed.
    static func appChoices(_ saved: String) -> [String] {
        var apps = AppState.shareableApps()
        if !saved.isEmpty, !apps.contains(saved) { apps.insert(saved, at: 0) }
        return apps
    }

    func permissionRow(
        _ name: String,
        _ ok: Bool,
        subtitle: String? = nil,
        button: String = "Open",
        action: @escaping () -> Void
    ) -> some View {
        SettingsRow(title: name, subtitle: subtitle) {
            HStack(spacing: 8) {
                Circle()
                    .fill(ok ? P.landed : P.ink3.opacity(0.4))
                    .frame(width: 6, height: 6)
                    .accessibilityHidden(true)
                Text(ok ? "Allowed" : "Not allowed")
                    .font(T.caption)
                    .foregroundStyle(ok ? P.ink2 : P.ink3)
                Button(button, action: action)
                    .buttonStyle(SecondaryButton())
            }
        }
    }

    // MARK: - Shortcuts

    func shortcuts(onCompactTitleChange: ((Bool) -> Void)? = nil) -> some View {
        SettingsPaneScroll(pane: .shortcuts, onCompactTitleChange: onCompactTitleChange) {
            SettingsSection(title: "Keyboard shortcuts") {
                SettingsRow(
                    title: "Push to talk (hold)",
                    help: SettingsHelpCatalog.shortcuts
                ) {
                    ShortcutRecorder(
                        current: state.companion.talk,
                        others: [state.companion.stop, state.companion.open],
                        clearable: false
                    ) { s in
                        if let s { state.companion.talk = s }
                    }
                }

                SettingsRow(
                    title: "Open command box",
                    subtitle: state.openShortcutNote,
                    subtitleColor: P.cutaway
                ) {
                    ShortcutRecorder(
                        current: state.companion.open,
                        others: [state.companion.talk, state.companion.stop],
                        clearable: true
                    ) { s in
                        state.companion.open = s
                    }
                }

                SettingsRow(title: "Stop everything") {
                    HStack(spacing: 8) {
                        Text("Always on")
                            .font(T.caption)
                            .foregroundStyle(P.ink3)
                        Keycap(text: "Esc Esc")
                    }
                }

                SettingsRow(
                    title: "Extra stop shortcut",
                    subtitle: state.shortcutNote,
                    subtitleColor: P.cutaway
                ) {
                    ShortcutRecorder(
                        current: state.companion.stop,
                        others: [state.companion.talk, state.companion.open],
                        clearable: true
                    ) { s in
                        state.companion.stop = s
                    }
                }

                SettingsRow(title: "Confirm or cancel") {
                    HStack(spacing: 6) {
                        Keycap(text: "Return")
                        Keycap(text: "Esc")
                    }
                }

                if state.companion.talk != .defaultTalk {
                    SettingsRow(title: "Push-to-talk shortcut") {
                        Button("Restore ⌃⌥") { state.companion.talk = .defaultTalk }
                            .buttonStyle(SecondaryButton())
                    }
                }
            }
        }
    }

    // MARK: - Voice

    func voice(onCompactTitleChange: ((Bool) -> Void)? = nil) -> some View {
        let micOptions: [ScreenLookDropdownOption<String>] = {
            var list: [ScreenLookDropdownOption<String>] = [
                ScreenLookDropdownOption(value: "", label: "System default", symbol: "mic")
            ]
            list.append(contentsOf: microphoneList.map {
                ScreenLookDropdownOption(value: $0.uid, label: $0.name, symbol: "mic")
            })
            if let uid = state.companion.microphoneUID,
               MicrophoneChoice.resolve(uid: uid, in: microphoneList) == nil {
                list.append(ScreenLookDropdownOption(value: uid, label: "Not connected (system default)", symbol: "mic.slash"))
            }
            return list
        }()

        let voiceOptions: [ScreenLookDropdownOption<String>] = {
            var list: [ScreenLookDropdownOption<String>] = [
                ScreenLookDropdownOption(value: "", label: "Built-in voice", symbol: "waveform")
            ]
            if state.voiceEngine == .voiceServer {
                list.append(contentsOf: serverVoices.map {
                    ScreenLookDropdownOption(value: $0.id, label: ScreenLookLabels.cleanVoiceLabel($0.label), symbol: "waveform")
                })
            } else {
                list.append(contentsOf: SpeechSettings.cloudVoices.map {
                    ScreenLookDropdownOption(value: $0, label: $0.capitalized, symbol: "waveform")
                })
            }
            return list
        }()

        let transportOptions = capabilities.transportAdapters.map { adapter in
            ScreenLookDropdownOption(
                value: adapter.id,
                label: adapter.label,
                subtitle: adapter.description,
                symbol: adapter.isLocal ? "desktopcomputer" : "bolt.horizontal.circle"
            )
        }

        return SettingsPaneScroll(pane: .voice, onCompactTitleChange: onCompactTitleChange) {
            SettingsSection(title: "Microphone") {
                SettingsRow(
                    title: "Input device",
                    help: SettingsHelpCatalog.microphone
                ) {
                    ScreenLookDropdown(
                        selection: Binding(
                            get: { state.companion.microphoneUID ?? "" },
                            set: { state.companion.microphoneUID = $0.isEmpty ? nil : $0 }
                        ),
                        options: micOptions,
                        placeholder: "System default",
                        minWidth: 170,
                        maxWidth: 236,
                        accessibilityLabel: "Microphone"
                    )
                }

                SettingsRow(title: "Audio format") {
                    Text(Self.audioFormatLabel(for: state))
                        .font(T.mono)
                        .foregroundStyle(P.ink2)
                }
            }

            VoiceStackSettingsSection(state: state)

            VoiceSpeechPrivacyAndModelsSection(state: state)

            SettingsSection(title: "Voice & Audio") {
                SettingsRow(
                    title: "Voice engine",
                    subtitle: capabilities.transportAdapters.first(where: { $0.id == capabilities.selectedTransportMode })?.description,
                    help: SettingsHelpCatalog.voiceTransport
                ) {
                    ScreenLookDropdown(
                        selection: Binding(
                            get: { capabilities.selectedTransportMode },
                            set: { mode in
                                capabilities.setTransportMode(mode)
                            }
                        ),
                        options: transportOptions,
                        placeholder: "Automatic (on-device)",
                        minWidth: 172,
                        maxWidth: 236,
                        popoverMinWidth: 280,
                        accessibilityLabel: "Voice engine"
                    )
                }

                SettingsToggleRow(
                    title: "Livestream & camera quiet mode",
                    subtitle: "Stay quiet when OBS is live or you are looking at the camera lens while remembering what you said",
                    help: SettingsHelpCatalog.nuanceScorers,
                    isOn: Binding(
                        get: { capabilities.livestreamCameraQuietMode },
                        set: { capabilities.setLivestreamQuietMode($0) }
                    )
                )

                ForEach(capabilities.nuanceScorers) { scorer in
                    SettingsToggleRow(
                        title: scorer.label,
                        subtitle: scorer.description,
                        isOn: Binding(
                            get: { capabilities.isScorerEnabled(scorer.id) },
                            set: { capabilities.setScorer(scorer.id, enabled: $0) }
                        )
                    )
                }
            }

            SettingsSection(title: "Speech playback") {
                SettingsToggleRow(
                    title: "Speak replies",
                    help: SettingsHelpCatalog.speakReplies,
                    isOn: Binding(
                        get: { state.voiceOn },
                        set: { enabled in
                            state.voiceOn = enabled
                            state.syncVoiceSettings(speakReplies: enabled)
                        }
                    )
                )

                SettingsRow(title: "Voice") {
                    ScreenLookDropdown(
                        selection: Binding(
                            get: { state.voiceName },
                            set: { picked in
                                state.voiceName = picked
                                state.syncVoiceSettings(ttsVoice: picked)
                            }
                        ),
                        options: voiceOptions,
                        placeholder: "Built-in voice",
                        minWidth: 160,
                        maxWidth: 224,
                        accessibilityLabel: "Voice"
                    )
                    .disabled(!state.voiceOn)
                    .task { serverVoices = await VoiceServerSpeech.voices() }
                }

                ScreenLookSliderRow(
                    title: "Speech rate",
                    value: Binding(
                        get: { state.voiceRate },
                        set: { rate in
                            state.voiceRate = rate
                            // Map 0...1 UI slider to 0.75...1.35 Kokoro speed
                            state.syncVoiceSettings(speechRate: 0.75 + (rate * 0.60))
                        }
                    ),
                    range: 0...1,
                    minLabel: "Slow",
                    maxLabel: "Fast",
                    sliderWidth: 140,
                    accessibilityLabel: "Speech rate"
                )
                .disabled(!state.voiceOn)

                SettingsRow(title: "Test voice") {
                    ScreenLookTactileButton(
                        title: "Play sample",
                        symbol: "play.fill",
                        variant: .secondary,
                        tooltip: "Speaks one sample line. No microphone needed."
                    ) {
                        state.playTestReply()
                    }
                    .disabled(!state.voiceOn)
                }
            }

            SettingsSection(title: "Sound effects & chimes") {
                SettingsRow(
                    title: "Sound packs, cues & quiet hours",
                    subtitle: "Manage sound packs, per-event rules, chimes, and quiet hours under Profiles"
                ) {
                    ScreenLookTactileButton(
                        title: "Configure…",
                        symbol: "speaker.wave.2",
                        variant: .secondary,
                        tooltip: "Open the unified Sound Effects, Chimes & Schedules settings panel"
                    ) {
                        selectPane(.profiles)
                    }
                }
            }

            AgentSeatNamesSection()
        }
        .onAppear { microphoneList = state.microphones.inputDevices() }
    }

    // MARK: - Startup

    var startupSection: some View {
        SettingsSection(title: "Startup") {
            SettingsToggleRow(
                title: "Open xdive at login",
                subtitle: state.launchAtLoginNote ?? "Keep xdive ready in your Mac menu bar after a restart.",
                isOn: Binding(
                    get: { state.launchAtLoginEnabled },
                    set: { on in state.setLaunchAtLogin(on) }
                )
            )
            SettingsToggleRow(
                title: "Check for updates daily",
                help: SettingsHelpCatalog.dailyUpdates,
                isOn: $state.updateDaily
            )
        }
        .onAppear {
            state.refreshLaunchAtLogin()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            state.refreshLaunchAtLogin()
        }
    }

    // MARK: - Memory & App Notes

    var memorySection: some View {
        let totalCount = memoryContents.preferences.count + memoryContents.tasks.count
        return SettingsSection(title: "Local memory") {
            SettingsToggleRow(
                title: "Remember recent tasks and preferences",
                help: SettingsHelpCatalog.localMemory,
                isOn: $state.companion.memoryEnabled
            )

            SettingsToggleRow(
                title: "Long-term memory",
                subtitle: "Recent context, searchable history, and archived sessions stored privately on this computer",
                help: SettingsHelpCatalog.longHorizonMemory,
                isOn: Binding(
                    get: { capabilities.longHorizonFTS5Enabled },
                    set: { capabilities.setLongHorizonFTS5($0) }
                )
            )

            SettingsToggleRow(
                title: "Remember quiet turns",
                subtitle: "Index livestream & unaddressed turns so \"act on what I just said\" recalls them instantly",
                isOn: Binding(
                    get: { capabilities.rememberQuietTurns },
                    set: { capabilities.setRememberQuietTurns($0) }
                )
            )
            .disabled(!capabilities.longHorizonFTS5Enabled)
            .opacity(capabilities.longHorizonFTS5Enabled ? 1.0 : 0.55)

            SettingsRow(
                title: "Stored memory",
                subtitle: memoryContents.isEmpty
                    ? "Nothing remembered yet"
                    : "\(totalCount) \(totalCount == 1 ? "item" : "items") saved locally"
            ) {
                HStack(spacing: 8) {
                    if !memoryContents.isEmpty {
                        Button(showingMemoryItems ? "Hide items" : "View items") {
                            withAnimation(Theme.Motion.snappy) { showingMemoryItems.toggle() }
                        }
                        .buttonStyle(SecondaryButton())
                    }
                    Button("Clear memory") {
                        state.clearMemory()
                        memoryContents = state.memory.load()
                        showingMemoryItems = false
                    }
                    .buttonStyle(SecondaryButton())
                    .disabled(memoryContents.isEmpty)
                }
            }

            if showingMemoryItems {
                ForEach(memoryContents.preferences) { e in
                    SettingsRow(title: "Preference") {
                        Text(e.text)
                            .font(T.callout)
                            .foregroundStyle(P.ink2)
                            .lineLimit(1)
                            .truncationMode(.tail)
                            .textSelection(.enabled)
                    }
                }
                ForEach(memoryContents.tasks) { e in
                    SettingsRow(title: "Task") {
                        Text(e.text)
                            .font(T.callout)
                            .foregroundStyle(P.ink2)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .textSelection(.enabled)
                    }
                }
            }
        }
        .onAppear { memoryContents = state.memory.load() }
    }

    /// Per-app notes (#143): the brain keeps them and sends an app's notes
    /// only while that app is the one xdive works in or the one in front.
    var appNotesSection: some View {
        SettingsSection(title: "Notes for one app") {
            SettingsRow(
                title: "App",
                subtitle: appNotes.answer.enabled ? nil : "Disabled in brain config (app_notes = false)",
                help: SettingsHelpCatalog.appNotes
            ) {
                ScreenLookDropdown(
                    selection: $noteApp,
                    options: [ScreenLookDropdownOption(value: "", label: "Choose a running app")] + appNotes.choices.map {
                        ScreenLookDropdownOption(value: $0, label: $0, symbol: "macwindow")
                    },
                    placeholder: "Choose a running app",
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
                    Button("Remove") { removeNotesApp = app }
                        .buttonStyle(SecondaryButton())
                        .disabled(appNotes.working)
                }
            }

            SettingsRow(title: "New note") {
                HStack(spacing: 8) {
                    ScreenLookTextField(placeholder: "One line, up to 200 chars", text: $noteText)
                        .frame(width: 210)
                        .disabled(!appNotes.isAvailable)
                        .accessibilityLabel("New note")
                    Button("Add note") {
                        appNotes.add(app: noteApp, note: noteText) { ok in if ok { noteText = "" } }
                    }
                    .buttonStyle(SecondaryButton())
                    .disabled(!appNotes.isAvailable || appNotes.working || noteApp.isEmpty || noteText.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
            if let err = appNotes.error, !err.isEmpty {
                Text(err)
                    .font(T.caption)
                    .foregroundStyle(P.cutaway)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, SettingsMetrics.rowHorizontalPadding)
                    .padding(.bottom, SettingsMetrics.rowVerticalPadding)
            }
        }
        .confirmationDialog(
            "Remove all notes for \(removeNotesApp ?? "this app")?",
            isPresented: Binding(get: { removeNotesApp != nil }, set: { if !$0 { removeNotesApp = nil } }),
            titleVisibility: .visible
        ) {
            Button("Remove all notes", role: .destructive) {
                if let app = removeNotesApp { appNotes.remove(app: app) }
                removeNotesApp = nil
            }
            Button("Cancel", role: .cancel) { removeNotesApp = nil }
        } message: {
            Text("Every note for this app is deleted. This cannot be undone.")
        }
        .onAppear {
            appNotes.refreshChoices()
            appNotes.refresh()
        }
    }

    // MARK: - About

    func about(onCompactTitleChange: ((Bool) -> Void)? = nil) -> some View {
        SettingsPaneScroll(pane: .about, onCompactTitleChange: onCompactTitleChange) {
            SettingsGroupCard {
                HStack(spacing: 12) {
                    DropMark(size: 36)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("xdive")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(P.ink)
                        Text("Version \(Xdive.buildIdentity()) · Open source, model-agnostic")
                            .font(T.callout)
                            .foregroundStyle(P.ink2)
                    }
                    Spacer(minLength: 12)
                    Button("Membership Card") { showingMembershipCard = true }
                        .buttonStyle(SecondaryButton())
                }
                .padding(.horizontal, SettingsMetrics.rowHorizontalPadding)
                .padding(.vertical, 12)
            }
            .sheet(isPresented: $showingMembershipCard) { MembershipCardSheet(state: state) }

            SettingsSection(title: "Diagnostics") {
                SettingsRow(
                    title: "Diagnostic report",
                    help: SettingsHelpCatalog.diagnosticReport
                ) {
                    HStack(spacing: 8) {
                        if let reportNote {
                            Text(reportNote)
                                .font(T.caption)
                                .foregroundStyle(P.landed)
                        }
                        Button("Copy report") {
                            reportNote = state.pasteboard.write(state.diagnosticReport()) ? "Copied" : "Could not copy"
                        }
                        .buttonStyle(SecondaryButton())
                    }
                }
            }
        }
    }
}

// MARK: - Voice Privacy & Local Models (avoids duplicating VoiceStackSettingsSection STT picker)

private struct VoiceSpeechPrivacyAndModelsSection: View {
    @ObservedObject var state: AppState
    @StateObject private var models = SpeechModels()

    var body: some View {
        let languageOptions = BrainLaunch.Voice.languages.map {
            ScreenLookDropdownOption(value: $0.code, label: $0.name, symbol: "globe")
        }

        VStack(alignment: .leading, spacing: SettingsMetrics.sectionSpacing) {
            SettingsSection(title: "Speech privacy") {
                SettingsToggleRow(
                    title: "Voice stays on this computer",
                    subtitle: LocalSpeechModel.named(state.speechModel).map { "Using \($0.name) on this computer" },
                    help: SettingsHelpCatalog.voiceLocal,
                    isOn: Binding(get: { state.voiceLocal }, set: { on in state.setVoiceLocal(on) })
                )

                ScreenLookSettingsRow(
                    title: "Recognition language",
                    help: SettingsHelpCatalog.voiceLanguage
                ) {
                    ScreenLookDropdown(
                        selection: Binding(get: { state.voiceLanguage }, set: { code in
                            state.voiceLanguage = code
                            state.brainSettingsChanged()
                        }),
                        options: languageOptions,
                        placeholder: "English",
                        minWidth: 150,
                        maxWidth: 220,
                        accessibilityLabel: "Recognition language"
                    )
                }
            }
            .onAppear { models.refresh() }

            SettingsSection(title: "Models on this computer") {
                if models.available {
                    if models.needsRuntime {
                        ScreenLookSettingsRow(
                            title: "On-device speech runtime",
                            subtitle: "Included in xdive.dmg; for source builds run: make app"
                        ) {
                            Text("Unavailable")
                                .font(T.caption)
                                .foregroundStyle(P.ink3)
                        }
                    }
                    ForEach(LocalSpeechModel.all) { m in
                        modelRow(m)
                    }
                } else {
                    ScreenLookSettingsRow(
                        title: "On-device speech runtime",
                        subtitle: "Built natively in Rust + Swift — run: make app"
                    ) {
                        Text("Unavailable")
                            .font(T.caption)
                            .foregroundStyle(P.ink3)
                    }
                }
            }
        }
    }

    private func modelRow(_ m: LocalSpeechModel) -> some View {
        let modelHelp = SettingHelpContent(
            id: "settings.speech-model.\(m.id)",
            title: m.name,
            summary: m.note
        )
        let errorLine: String? = {
            if case .failed(let why) = models.state(m.id) { return why }
            return models.removalErrors[m.id]
        }()

        return ScreenLookSettingsRow(
            title: m.name,
            subtitle: errorLine ?? m.size,
            subtitleColor: errorLine != nil ? P.cutaway : P.ink3,
            help: modelHelp
        ) {
            HStack(spacing: ScreenLookMetrics.actionClusterSpacing) {
                switch models.state(m.id) {
                case .checking, .unavailable:
                    ProgressView().controlSize(.small)
                case .missing, .failed:
                    ScreenLookTactileButton(title: "Download", variant: .secondary) {
                        models.install(m.id) { state.speechModel = m.id }
                    }
                    .disabled(models.working != nil || models.needsRuntime)
                case .downloading(let p):
                    ProgressView(value: p).frame(width: 90)
                    Text("\(Int(p * 100))%")
                        .font(T.mono.monospacedDigit())
                        .foregroundStyle(P.ink2)
                    ScreenLookTactileButton(title: "Cancel", variant: .secondary) {
                        models.cancel()
                    }
                case .ready:
                    if state.speechModel == m.id {
                        ScreenLookBadgePill(text: "In use", tone: P.landed)
                    }
                    ScreenLookTactileButton(title: "Remove", variant: .secondary) {
                        if state.speechModel == m.id { state.speechModel = "" }
                        models.remove(m.id)
                    }
                    .disabled(models.working != nil)
                }
            }
        }
    }
}

// MARK: - Unified Settings Primitives (ONE Card, ONE Row, ONE Segmented Control, ZERO Card-in-Card)

/// Raycast-style large centered Hero Header rendered at the top of every Settings pane:
/// 52×52 crisp squircle icon (`XdiveMark` for About, `SettingsSidebarIconTile` for all other panes),
/// 24pt bold centered title, and 13pt `P.ink3` 1-line plain-English subtitle.
struct SettingsPaneHeroHeader: View {
    let pane: SettingsView.Pane

    var body: some View {
        VStack(spacing: 10) {
            if pane == .about {
                XdiveMark(size: 52)
            } else {
                SettingsSidebarIconTile(symbol: pane.iconSymbol, selected: true, size: 52)
            }

            VStack(spacing: 4) {
                Text(pane.rawValue)
                    .font(.system(size: 24, weight: .bold))
                    .foregroundStyle(P.ink)
                    .multilineTextAlignment(.center)

                Text(pane.subtitle)
                    .font(.system(size: 13))
                    .foregroundStyle(P.ink3)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 8)
        .padding(.bottom, 6)
        .accessibilityElement(children: .combine)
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

struct SettingsPaneScroll<Content: View>: View {
    let pane: SettingsView.Pane
    var onCompactTitleChange: ((Bool) -> Void)? = nil
    @ViewBuilder let content: () -> Content

    var body: some View {
        ScrollView(.vertical, showsIndicators: false) {
            VStack(alignment: .leading, spacing: SettingsMetrics.sectionSpacing) {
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

/// Canonical divider-free Settings card container:
/// - Pure crisp `#FFFFFF` in Light mode with neutral `0.75pt` outer border & subtle contact shadow (ZERO yellow/beige!)
/// - Calm lifted neutral surface in Dark mode with subtle specular rim
/// - ZERO horizontal padding on the container itself: every child `SettingsRow` enforces
///   the exact canonical `16pt` left/right horizontal inset so every right-edge control aligns pixel-exact.
struct SettingsGroupCard<Content: View>: View {
    @ViewBuilder let content: () -> Content
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let isDark = colorScheme == .dark
        let shape = RoundedRectangle(cornerRadius: SettingsMetrics.cardCornerRadius, style: .continuous)

        VStack(alignment: .leading, spacing: 0) {
            content()
        }
        .padding(.vertical, 2)
        .frame(maxWidth: .infinity, alignment: .leading)
        .clipShape(shape)
        .background {
            ZStack {
                shape.fill(isDark ? Color.white.opacity(0.055) : Color.white)
                    .shadow(color: Color.black.opacity(isDark ? 0.22 : 0.045), radius: 2.5, y: 1)
                shape.inset(by: 0.5)
                    .stroke(Color.white.opacity(isDark ? 0.08 : 0.90), lineWidth: 1)
                    .offset(y: 0.5)
                    .mask(shape)
                shape.strokeBorder(
                    isDark ? Color.white.opacity(0.09) : Color.black.opacity(0.085),
                    lineWidth: 0.75
                )
            }
        }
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

/// Canonical Settings row inside `SettingsGroupCard`:
/// uniform `16pt` left and right padding, `10pt` vertical padding, `44pt` min height,
/// clean 1-line title + optional `?` help popover button, and right-aligned control slot.
/// Zero hover background mutation on non-clickable rows, zero nested card boxes!
struct SettingsRow<Trailing: View>: View {
    let title: String
    var subtitle: String? = nil
    var subtitleColor: Color = P.ink3
    var help: SettingHelpContent? = nil
    @ViewBuilder let trailing: () -> Trailing

    var body: some View {
        ScreenLookSettingsRow(
            title: title,
            subtitle: subtitle,
            subtitleColor: subtitleColor,
            help: help,
            trailing: trailing
        )
    }
}

/// Canonical toggle row reusing `SettingsRow` + `CanopySwitchTrack`.
struct SettingsToggleRow: View {
    let title: String
    var subtitle: String? = nil
    var help: SettingHelpContent? = nil
    @Binding var isOn: Bool

    var body: some View {
        SettingsRow(title: title, subtitle: subtitle, help: help) {
            Button {
                isOn.toggle()
            } label: {
                CanopySwitchTrack(isOn: isOn)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(title)
            .accessibilityValue(isOn ? "On" : "Off")
        }
    }
}

/// Canonical tactile segmented picker aligned to `PrimaryButton` / `SecondaryButton` height (`28pt`)
/// and exact `16pt` right-edge alignment inside `SettingsRow`:
/// - Selected thumb wears `TactileButtonFace(primary: false)` (pure `#FFFFFF` + neutral-gray bevel in Light mode)
/// - Track sits flush with zero AppKit `NSSegmentedControl` bezel overhang and zero nested gray row wrapper.
struct SettingsSegmentedControl<Selection: Hashable>: View {
    @Binding var selection: Selection
    let options: [(value: Selection, label: String)]
    var accessibilityLabel: String = ""

    @ViewState private var hovered: Selection?
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        let isDark = colorScheme == .dark
        let trackInset: CGFloat = 2
        let trackShape = RoundedRectangle(cornerRadius: Theme.Radius.button, style: .continuous)
        let thumbRadius = Theme.Radius.concentricInner(outer: Theme.Radius.button, inset: trackInset)

        HStack(spacing: 2) {
            ForEach(Array(options.enumerated()), id: \.offset) { _, option in
                let isSelected = selection == option.value
                let isHovered = hovered == option.value
                Button {
                    withAnimation(Theme.Motion.snappy) {
                        selection = option.value
                    }
                } label: {
                    Text(option.label)
                        .font(.system(size: 12, weight: isSelected ? .semibold : .medium))
                        .foregroundStyle(isSelected ? P.ink : P.ink2)
                        .lineLimit(1)
                        .frame(maxWidth: .infinity)
                        .frame(height: 24)
                        .background {
                            if isSelected {
                                TactileButtonFace(primary: false, pressed: false, cornerRadius: thumbRadius)
                            } else if isHovered && isEnabled {
                                RoundedRectangle(cornerRadius: thumbRadius, style: .continuous)
                                    .fill(isDark ? Color.white.opacity(0.06) : Color.black.opacity(0.04))
                            }
                        }
                        .contentShape(RoundedRectangle(cornerRadius: thumbRadius, style: .continuous))
                }
                .buttonStyle(TactilePressStyle())
                .onHover { over in
                    hovered = over ? option.value : (hovered == option.value ? nil : hovered)
                }
                .accessibilityLabel("\(accessibilityLabel): \(option.label)")
                .accessibilityAddTraits(isSelected ? .isSelected : [])
            }
        }
        .padding(trackInset)
        .frame(height: TactileButtonStyle.height)
        .background(
            trackShape.fill(isDark ? Color.white.opacity(0.07) : Color.black.opacity(0.055))
        )
        .overlay(
            trackShape.strokeBorder(isDark ? Color.white.opacity(0.06) : Color.black.opacity(0.06), lineWidth: 0.5)
        )
        .opacity(isEnabled ? 1.0 : 0.5)
        .animation(Theme.Motion.snappy, value: selection)
    }
}

/// Compact flat/subtle tactile stepper (`3 s  −  +`) built on `ScreenLookTactileButton`.
struct SettingsStepperControl: View {
    @Binding var value: Int
    let range: ClosedRange<Int>
    let valueText: String
    var accessibilityLabel: String = ""

    var body: some View {
        HStack(spacing: 6) {
            Text(valueText)
                .font(T.mono.monospacedDigit())
                .foregroundStyle(P.ink2)
                .frame(minWidth: 32, alignment: .trailing)

            ScreenLookTactileButton(
                symbol: "minus",
                variant: .subtle,
                minWidth: 26,
                height: 26,
                cornerRadius: ScreenLookMetrics.nestedCornerRadius,
                accessibilityLabelText: "Decrease \(accessibilityLabel)"
            ) {
                if value > range.lowerBound { value -= 1 }
            }
            .disabled(value <= range.lowerBound)

            ScreenLookTactileButton(
                symbol: "plus",
                variant: .subtle,
                minWidth: 26,
                height: 26,
                cornerRadius: ScreenLookMetrics.nestedCornerRadius,
                accessibilityLabelText: "Increase \(accessibilityLabel)"
            ) {
                if value < range.upperBound { value += 1 }
            }
            .disabled(value >= range.upperBound)
        }
    }
}

// MARK: - V80-7 Custom Models (Flat Top-Level SettingsSection, ZERO Card-in-Card)

private struct HarnessesAndBYOModelsSection: View {
    @ViewState private var providerTemplates: [BYOProviderTemplate] = []
    @ViewState private var customModels: [BYOModelEntry] = []
    @ViewState private var showingAddForm = false

    @ViewState private var selectedPresetId = "ollama"
    @ViewState private var draftDisplayName = ""
    @ViewState private var draftBaseURL = "http://127.0.0.1:11434/v1"
    @ViewState private var draftModelId = ""
    @ViewState private var draftAPIStyle = "openai-compatible"
    @ViewState private var draftAPIKey = ""
    @ViewState private var draftError: String?

    private let store = BYOModelStore()
    private let featuredPresetIds = [
        "ollama", "lm-studio", "mlx-local", "muse-glimmer-local", "openrouter", "groq", "deepseek", "custom-openai-compatible",
    ]

    private var quickPresets: [BYOProviderTemplate] {
        let byId = Dictionary(uniqueKeysWithValues: providerTemplates.map { ($0.id, $0) })
        let ordered = featuredPresetIds.compactMap { byId[$0] }
        return ordered.isEmpty ? Array(providerTemplates.prefix(7)) : ordered
    }

    private var selectedTemplate: BYOProviderTemplate? {
        providerTemplates.first(where: { $0.id == selectedPresetId })
    }

    var body: some View {
        VStack(alignment: .leading, spacing: SettingsMetrics.sectionSpacing) {
            customModelsSection
        }
        .onAppear(perform: reloadAll)
    }

    private var customModelsSection: some View {
        SettingsSection(title: "Custom models") {
            SettingsRow(
                title: "Bring your own endpoint",
                subtitle: customModels.isEmpty ? "Ollama, LM Studio, MLX, OpenRouter, Groq, DeepSeek" : "\(customModels.count) configured",
                help: SettingsHelpCatalog.customModels
            ) {
                Button(showingAddForm ? "Close" : "Add model") {
                    withAnimation(Theme.Motion.snappy) {
                        showingAddForm.toggle()
                        draftError = nil
                        if showingAddForm { applyPreset(selectedPresetId) }
                    }
                }
                .buttonStyle(SecondaryButton())
            }

            if showingAddForm {
                addModelInlineFields
            }

            ForEach(customModels) { model in
                byoModelRow(model)
            }
        }
    }

    private var addModelInlineFields: some View {
        VStack(alignment: .leading, spacing: 10) {
            if !quickPresets.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(quickPresets) { preset in
                            let active = selectedPresetId == preset.id
                            Button {
                                applyPreset(preset.id)
                            } label: {
                                HStack(spacing: 5) {
                                    ProviderLogoView(provider: preset.id, size: 12)
                                    Text(preset.name)
                                        .font(T.caption)
                                        .foregroundStyle(active ? P.ink : P.ink2)
                                }
                                .padding(.horizontal, 9)
                                .frame(height: 26)
                                .background(
                                    Group {
                                        if active {
                                            TactileButtonFace(primary: false, pressed: false, cornerRadius: Theme.Radius.chip)
                                        } else {
                                            RoundedRectangle(cornerRadius: Theme.Radius.chip, style: .continuous)
                                                .fill(P.glassWell)
                                        }
                                    }
                                )
                            }
                            .buttonStyle(TactilePressStyle())
                        }
                    }
                }
            }

            VStack(alignment: .leading, spacing: 8) {
                ScreenLookTextField(
                    placeholder: "e.g. Local Qwen3 or OpenRouter Sonnet",
                    text: $draftDisplayName
                )
                .accessibilityLabel("Display name")
                ScreenLookTextField(
                    placeholder: "https://openrouter.ai/api/v1",
                    text: $draftBaseURL,
                    monospaced: true
                )
                .accessibilityLabel("Base URL")
                ScreenLookTextField(
                    placeholder: selectedTemplate?.exampleModels.first ?? "e.g. qwen3:8b",
                    text: $draftModelId,
                    monospaced: true
                )
                .accessibilityLabel("Model ID")

                HStack(spacing: 8) {
                    ScreenLookDropdown(
                        selection: $draftAPIStyle,
                        simpleOptions: [
                            ("openai-compatible", "OpenAI-Compatible"),
                            ("anthropic", "Anthropic"),
                            ("gemini", "Gemini"),
                        ],
                        placeholder: "API style",
                        minWidth: 156,
                        maxWidth: 180,
                        accessibilityLabel: "API style"
                    )

                    ScreenLookTextField(placeholder: "API key (optional)", text: $draftAPIKey, isSecure: true)
                }

                if let draftError {
                    Text(draftError)
                        .font(T.caption)
                        .foregroundStyle(P.cutaway)
                }

                HStack(spacing: 8) {
                    Spacer(minLength: 0)
                    Button("Cancel") {
                        withAnimation(Theme.Motion.snappy) {
                            showingAddForm = false
                            draftError = nil
                            draftAPIKey = ""
                        }
                    }
                    .buttonStyle(SecondaryButton())
                    Button("Save model") { saveDraftModel() }
                        .buttonStyle(PrimaryButton())
                }
            }
        }
        .padding(.horizontal, SettingsMetrics.rowHorizontalPadding)
        .padding(.vertical, 12)
    }

    private func byoModelRow(_ model: BYOModelEntry) -> some View {
        HStack(spacing: Theme.Space.s12) {
            ProviderLogoView(provider: model.providerId, size: 17)
                .frame(width: 24, height: 24)
            VStack(alignment: .leading, spacing: 2) {
                Text(model.displayName)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(model.enabled ? P.ink : P.ink3)
                    .lineLimit(1)
                Text("\(model.modelId) · \(model.baseURL)")
                    .font(T.caption)
                    .foregroundStyle(P.ink3)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            Spacer(minLength: Theme.Space.s12)
            Button {
                let nextState = !model.enabled
                if let next = try? store.setEnabled(id: model.id, enabled: nextState) {
                    customModels = next
                }
            } label: {
                CanopySwitchTrack(isOn: model.enabled)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Enable \(model.displayName)")

            GlassActionButton(icon: "trash", tooltip: "Remove \(model.displayName)", destructive: true) {
                removeModel(model)
            }
        }
        .padding(.horizontal, SettingsMetrics.rowHorizontalPadding)
        .padding(.vertical, SettingsMetrics.rowVerticalPadding)
        .frame(minHeight: SettingsMetrics.rowMinHeight)
    }

    private func reloadAll() {
        providerTemplates = BYOProviderCatalog.loadOrDefault()
        customModels = store.load()
    }

    private func applyPreset(_ presetId: String) {
        selectedPresetId = presetId
        guard let preset = providerTemplates.first(where: { $0.id == presetId }) else { return }
        draftBaseURL = preset.defaultBaseURL
        draftAPIStyle = preset.apiStyle
        let trimmedName = draftDisplayName.trimmingCharacters(in: .whitespacesAndNewlines)
        let knownPresetNames = Set(providerTemplates.map(\.name))
        if trimmedName.isEmpty || knownPresetNames.contains(trimmedName) {
            draftDisplayName = preset.name
        }
        let trimmedModel = draftModelId.trimmingCharacters(in: .whitespacesAndNewlines)
        let knownExampleModels = Set(providerTemplates.flatMap(\.exampleModels))
        if (trimmedModel.isEmpty || knownExampleModels.contains(trimmedModel)),
           let sample = preset.exampleModels.first {
            draftModelId = sample
        }
    }

    private func saveDraftModel() {
        let modelId = draftModelId.trimmingCharacters(in: .whitespacesAndNewlines)
        let displayName = draftDisplayName.trimmingCharacters(in: .whitespacesAndNewlines)
        let entryId = BYOModelEntry.makeId(providerId: selectedPresetId, modelId: modelId, displayName: displayName)
        let rawKey = draftAPIKey.trimmingCharacters(in: .whitespacesAndNewlines)
        let keyAccount = rawKey.isEmpty ? nil : BYOModelEntry.makeKeychainAccount(for: entryId)

        let draft = BYOModelEntry(
            id: entryId,
            displayName: displayName,
            providerId: selectedPresetId,
            baseURL: draftBaseURL,
            modelId: modelId,
            apiStyle: draftAPIStyle,
            apiKeyRef: keyAccount,
            enabled: true
        )

        switch draft.validated() {
        case .failure(let err):
            draftError = err.localizedDescription
        case .success(let valid):
            if let keyAccount, !rawKey.isEmpty {
                guard KeychainStore.save(rawKey, account: keyAccount) else {
                    draftError = "Could not save API key to Keychain. Try again."
                    return
                }
            }
            do {
                customModels = try store.upsert(valid)
                draftDisplayName = ""
                draftModelId = ""
                draftAPIKey = ""
                draftError = nil
                withAnimation(Theme.Motion.snappy) { showingAddForm = false }
            } catch {
                draftError = error.localizedDescription
            }
        }
    }

    private func removeModel(_ model: BYOModelEntry) {
        if let keyRef = model.apiKeyRef {
            KeychainStore.delete(account: keyRef)
        }
        if let next = try? store.remove(id: model.id) {
            customModels = next
        }
    }
}

// MARK: - Crisp Monochrome Icon Tile (Pure White in Light Mode, Lifted Neutral in Dark Mode)

/// Crisp monochrome squircle icon tile shared by Settings sidebar rows (`22pt`) and centered
/// Hero Headers (`52pt`):
/// - Light mode (both selected & unselected): pure `Color.white` fill + subtle neutral outer border
///   and ultra-subtle contact shadow — ZERO inverted muddy gray fill.
/// - Dark mode: clean lifted neutral fill (`Color.white.opacity(0.16 / 0.09)`) + subtle outer hairline.
struct SettingsSidebarIconTile: View {
    let symbol: String
    var selected: Bool = false
    var size: CGFloat = 22

    @Environment(\.colorScheme) private var colorScheme

    static func cornerRadius(for size: CGFloat) -> CGFloat {
        max(5, round(size * 0.27))
    }

    var body: some View {
        let isDark = colorScheme == .dark
        let isHero = size >= 40
        let corner = Self.cornerRadius(for: size)
        let shape = RoundedRectangle(cornerRadius: corner, style: .continuous)

        let fill: Color = isDark
            ? Color.white.opacity(selected ? 0.16 : 0.09)
            : Color.white

        let border: Color = isDark
            ? Color.white.opacity(selected ? 0.18 : 0.11)
            : Color.black.opacity(selected ? 0.14 : 0.09)

        let shadowOpacity: Double = isDark
            ? (selected ? 0.24 : 0.14)
            : (selected ? 0.08 : 0.04)

        ZStack {
            shape
                .fill(fill)
                .shadow(
                    color: Color.black.opacity(shadowOpacity),
                    radius: isHero ? 4 : 1,
                    y: isHero ? 2 : 0.5
                )
            shape
                .strokeBorder(border, lineWidth: isHero ? 0.75 : 0.5)
            Image(systemName: symbol)
                .font(.system(size: round(size * 0.48), weight: selected ? .semibold : .medium))
                .foregroundStyle(selected ? P.ink : P.ink2)
        }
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

    @ViewState private var hoveredPane: SettingsView.Pane?
    @ViewState private var profileHovered = false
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

            let profileSelected = (selectedPane ?? .general) == .profiles
            Button {
                withAnimation(Theme.Motion.snappy) {
                    searchText = ""
                    selectedPane = .profiles
                }
            } label: {
                HStack(spacing: 9) {
                    PersonalSignatureOrb(profile: profile, size: 30)
                        .padding(2)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(profile.name)
                            .font(.system(size: 12.5, weight: .semibold))
                            .foregroundStyle(P.ink)
                            .lineLimit(1)
                        Text("Active profile")
                            .font(.system(size: 10.5))
                            .foregroundStyle(P.ink2)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 4)
                    Image(systemName: "chevron.right")
                        .font(.system(size: 9.5, weight: .semibold))
                        .foregroundStyle(P.ink3)
                }
                .padding(.leading, SettingsMetrics.sidebarProfileRowCornerInset)
                .padding(.vertical, SettingsMetrics.sidebarProfileRowCornerInset)
                .padding(.trailing, SettingsMetrics.sidebarRowTrailingPadding)
                .background(
                    RoundedRectangle(cornerRadius: SettingsMetrics.sidebarRowCornerRadius, style: .continuous)
                        .fill(
                            profileSelected
                                ? (isDark ? Color.white.opacity(0.10) : Color.black.opacity(0.065))
                                : (profileHovered ? (isDark ? Color.white.opacity(0.05) : Color.black.opacity(0.035)) : Color.clear)
                        )
                )
                .contentShape(RoundedRectangle(cornerRadius: SettingsMetrics.sidebarRowCornerRadius, style: .continuous))
            }
            .buttonStyle(.plain)
            .onHover { profileHovered = $0 }
            .padding(.horizontal, contentInset)
            .padding(.bottom, 10)
            .accessibilityLabel("Active profile: \(profile.name). Open Profiles settings.")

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
            VStack(spacing: 6) {
                Text("No matching settings")
                    .font(T.callout)
                    .foregroundStyle(P.ink3)
                Button("Clear search") { searchText = "" }
                    .buttonStyle(LinkButton(color: P.ink2))
            }
            .frame(maxWidth: .infinity)
            .padding(.top, 24)
        } else {
            VStack(spacing: 2) {
                ForEach(filteredPanes) { p in
                    let isSelected = (selectedPane ?? .general) == p
                    let isHovered = hoveredPane == p
                    Button {
                        withAnimation(Theme.Motion.snappy) {
                            selectedPane = p
                        }
                    } label: {
                        HStack(spacing: 9) {
                            SettingsSidebarIconTile(
                                symbol: p.iconSymbol,
                                selected: isSelected,
                                size: SettingsMetrics.sidebarIconSize
                            )
                            Text(p.rawValue)
                                .font(.system(size: 13, weight: isSelected ? .semibold : .regular))
                                .foregroundStyle(isSelected ? P.ink : P.ink2)
                                .lineLimit(1)
                            Spacer(minLength: 0)
                        }
                        .padding(.leading, SettingsMetrics.sidebarRowCornerInset)
                        .padding(.vertical, SettingsMetrics.sidebarRowCornerInset)
                        .padding(.trailing, SettingsMetrics.sidebarRowTrailingPadding)
                        .background(
                            RoundedRectangle(cornerRadius: SettingsMetrics.sidebarRowCornerRadius, style: .continuous)
                                .fill(
                                    isSelected
                                        ? (colorScheme == .dark ? Color.white.opacity(0.10) : Color.black.opacity(0.065))
                                        : (isHovered ? (colorScheme == .dark ? Color.white.opacity(0.05) : Color.black.opacity(0.035)) : Color.clear)
                                )
                        )
                        .contentShape(RoundedRectangle(cornerRadius: SettingsMetrics.sidebarRowCornerRadius, style: .continuous))
                    }
                    .buttonStyle(.plain)
                    .onHover { hovering in
                        hoveredPane = hovering ? p : (hoveredPane == p ? nil : hoveredPane)
                    }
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
                Text("Screen Look")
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
                        Image(systemName: "checkmark.circle.fill")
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
            .background {
                if selected {
                    TactileButtonFace(primary: false, pressed: false, cornerRadius: Theme.Radius.card)
                } else {
                    shape.fill(hovered
                        ? (isDark ? Color.white.opacity(0.075) : Color.black.opacity(0.055))
                        : (isDark ? Color.white.opacity(0.04) : Color.black.opacity(0.032)))
                }
            }
            .contentShape(shape)
        }
        .buttonStyle(TactilePressStyle())
        .onHover { hovered = $0 }
        .help(preset.subtitle)
        .accessibilityLabel("Screen Look: \(preset.name), \(preset.subtitle)")
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

// MARK: - Unified DATA-Driven Multi-Style Avatar Picker (Characters, Dimensional, Globs, Geometric, 3D VRM, + Custom Packs)

/// Renders ALL styles loaded from `AvatarStyleRegistry` (`styles.json` + `~/.xdive/avatar-styles/<slug>/`)
/// plus the `"Create your own characters"` card in a clean responsive 2-column grid of unified
/// lifted-vs-flat `TactileButtonFace` cards (pure `#FFFFFF` white in light mode, neutral recessed
/// unselected cards, zero card-in-card, zero yellow/beige tint).
struct AvatarStylePickerRow: View {
    @ObservedObject private var styleStore = AvatarStyleStore.shared
    var overrideSelection: AvatarStylePreference? = nil
    var registry: AvatarStyleRegistry = .shared

    private var activeStyle: AvatarStylePreference {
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
                Text("Agent avatars")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(P.ink3)
                SettingHelpButton(SettingsHelpCatalog.agentAvatars)
            }
            .padding(.horizontal, Theme.Space.s4)

            LazyVGrid(columns: gridColumns, spacing: 10) {
                ForEach(displayedStyles) { definition in
                    let isSelected = definition.matches(activeStyle)
                    AvatarStyleOptionCard(
                        definition: definition,
                        selected: isSelected
                    ) {
                        withAnimation(Theme.Motion.snappy) {
                            styleStore.style = definition.preference
                        }
                    }
                }

                CreateCustomAvatarsCard()
            }
        }
        .onAppear {
            if registry === styleStore.registry {
                styleStore.refreshAvailableStyles()
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            if registry === styleStore.registry {
                styleStore.refreshAvailableStyles()
            }
        }
    }
}

/// Companion action card in `Settings > General > Agent avatars` that copies an L082 banana-explicit
/// self-contained prompt instructing any AI to propose 3 personalized styles, generate 24+ portraits
/// (with connected tools OR clean Gemini/ChatGPT manual fallback), and drop them into
/// `~/.xdive/avatar-styles/<style-slug>/` for zero-recompile auto-discovery.
struct CreateCustomAvatarsCard: View {
    var copyHandler: ((String) -> Void)? = nil

    @ViewState private var copied = false
    @ViewState private var hovered = false
    @ViewState private var resetTask: Task<Void, Never>?
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let isDark = colorScheme == .dark
        let shape = RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous)
        let cardFill: Color = hovered
            ? (isDark ? Color.white.opacity(0.075) : Color.black.opacity(0.052))
            : (isDark ? Color.white.opacity(0.04) : Color.black.opacity(0.032))
        let cardStroke: Color = isDark ? Color.white.opacity(0.12) : Color.black.opacity(0.09)
        let pillFill: Color = copied
            ? P.landed.opacity(isDark ? 0.18 : 0.12)
            : (isDark ? Color.white.opacity(0.09) : Color.black.opacity(0.055))

        VStack(spacing: Theme.Space.s8) {
            HStack(spacing: -8) {
                previewDot(color: isDark ? Color.white.opacity(0.10) : Color.black.opacity(0.06), size: 28)
                ZStack {
                    Circle()
                        .fill(P.canopy.opacity(isDark ? 0.22 : 0.14))
                        .overlay(
                            Circle()
                                .strokeBorder(P.canopy.opacity(isDark ? 0.45 : 0.30), style: StrokeStyle(lineWidth: 1.25, dash: [3, 2.5]))
                        )
                    Image(systemName: "sparkles")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(P.canopy)
                }
                .frame(width: 38, height: 38)
                .zIndex(1)
                previewDot(color: isDark ? Color.white.opacity(0.10) : Color.black.opacity(0.06), size: 28)
            }
            .frame(height: 48)
            .frame(maxWidth: .infinity)

            VStack(spacing: 4) {
                Text(CustomAvatarPromptCatalog.cardTitle)
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(P.ink)
                    .lineLimit(1)

                Button(action: copyPromptToClipboard) {
                    HStack(spacing: 4) {
                        Image(systemName: copied ? "checkmark" : "doc.on.doc")
                            .font(.system(size: 10, weight: .semibold))
                        Text(copied ? CustomAvatarPromptCatalog.copiedButtonTitle : CustomAvatarPromptCatalog.buttonTitle)
                            .font(.system(size: 10.5, weight: .medium))
                            .lineLimit(1)
                            .minimumScaleFactor(0.86)
                    }
                    .foregroundStyle(copied ? P.landed : P.ink2)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(Capsule(style: .continuous).fill(pillFill))
                }
                .buttonStyle(.plain)
                .help("Copies a complete prompt for your AI to design and install a custom 24-character avatar pack into ~/.xdive/avatar-styles/")
                .accessibilityLabel(copied ? CustomAvatarPromptCatalog.copiedButtonTitle : CustomAvatarPromptCatalog.buttonTitle)
            }
        }
        .padding(.horizontal, Theme.Space.s12)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background {
            shape.fill(cardFill)
                .overlay(
                    shape.strokeBorder(cardStroke, style: StrokeStyle(lineWidth: 1, dash: [4, 3]))
                )
        }
        .contentShape(shape)
        .onHover { hovered = $0 }
        .onDisappear { resetTask?.cancel() }
    }

    private func previewDot(color: Color, size: CGFloat) -> some View {
        Circle()
            .fill(color)
            .overlay(
                Circle()
                    .strokeBorder(colorScheme == .dark ? Color.white.opacity(0.14) : Color.black.opacity(0.08), lineWidth: 0.75)
            )
            .frame(width: size, height: size)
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
    let definition: AvatarStyleDefinition
    let selected: Bool
    let action: () -> Void

    @ViewState private var hovered = false
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let isDark = colorScheme == .dark
        let shape = RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous)

        Button(action: action) {
            VStack(spacing: Theme.Space.s8) {
                previewTrio
                    .frame(height: 48)
                    .frame(maxWidth: .infinity)

                VStack(spacing: 2) {
                    Text(definition.title)
                        .font(.system(size: 12.5, weight: selected ? .semibold : .medium))
                        .foregroundStyle(selected ? P.ink : P.ink2)
                        .lineLimit(1)
                    Text(definition.subtitle)
                        .font(.system(size: 10.5))
                        .foregroundStyle(P.ink3)
                        .lineLimit(1)
                }
            }
            .padding(.horizontal, Theme.Space.s12)
            .padding(.vertical, 10)
            .frame(maxWidth: .infinity)
            .background {
                if selected {
                    TactileButtonFace(primary: false, pressed: false, cornerRadius: Theme.Radius.card)
                } else {
                    shape.fill(hovered
                        ? (isDark ? Color.white.opacity(0.075) : Color.black.opacity(0.055))
                        : (isDark ? Color.white.opacity(0.04) : Color.black.opacity(0.032)))
                }
            }
            .contentShape(shape)
        }
        .buttonStyle(TactilePressStyle())
        .onHover { hovered = $0 }
        .accessibilityLabel("\(definition.title): \(definition.subtitle)")
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    @ViewBuilder
    private var previewTrio: some View {
        switch definition.kind {
        case .illustratedCharacter:
            HStack(alignment: .bottom, spacing: 8) {
                LivingActorAvatar(
                    actorId: "Ada",
                    size: 30,
                    speaking: false,
                    showCornerBadge: false,
                    lookOverride: CGPoint(x: 0.35, y: -0.05),
                    styleOverride: .illustratedCharacter
                )
                LivingActorAvatar(
                    actorId: "Neon",
                    size: 40,
                    speaking: true,
                    speechLevel: 0.65,
                    showCornerBadge: false,
                    lookOverride: CGPoint(x: 0.0, y: -0.06),
                    mouthOverride: 0.48,
                    styleOverride: .illustratedCharacter
                )
                LivingActorAvatar(
                    actorId: "Theo",
                    size: 30,
                    speaking: false,
                    showCornerBadge: false,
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
                    showCornerBadge: false,
                    lookOverride: CGPoint(x: 0.25, y: -0.04),
                    styleOverride: definition.preference,
                    definitionOverride: definition
                )
                LivingActorAvatar(
                    actorId: centerId,
                    size: 40,
                    speaking: true,
                    speechLevel: 0.65,
                    showCornerBadge: false,
                    lookOverride: CGPoint(x: 0.0, y: -0.04),
                    mouthOverride: 0.46,
                    styleOverride: definition.preference,
                    definitionOverride: definition
                )
                LivingActorAvatar(
                    actorId: rightId,
                    size: 30,
                    speaking: false,
                    showCornerBadge: false,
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
                    circularFrame: false,
                    lookOverride: CGPoint(x: 0.42, y: -0.06)
                )
                GlobsAvatarView(
                    actorId: "Nimbus",
                    kindOverride: .nimbus,
                    emotion: .happy,
                    size: 42,
                    speaking: true,
                    speechLevel: 0.65,
                    circularFrame: false,
                    lookOverride: CGPoint(x: 0.0, y: -0.06),
                    mouthOverride: 0.50
                )
                GlobsAvatarView(
                    actorId: "Clover",
                    kindOverride: .clover,
                    emotion: .wink,
                    size: 32,
                    speaking: false,
                    circularFrame: false,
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
                    circularFrame: false,
                    lookOverride: CGPoint(x: 0.32, y: -0.05)
                )
                GeometricAvatarView(
                    actorId: "Neon",
                    shapeIdOverride: "flower",
                    colorIdOverride: "clay",
                    size: 42,
                    speaking: true,
                    speechLevel: 0.65,
                    circularFrame: false,
                    lookOverride: CGPoint(x: 0.0, y: -0.05),
                    mouthOverride: 0.48
                )
                GeometricAvatarView(
                    actorId: "Theo",
                    shapeIdOverride: "squircle",
                    colorIdOverride: "plum",
                    size: 32,
                    speaking: false,
                    circularFrame: false,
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
                    speaking: true,
                    speechLevel: 0.65,
                    lookOverride: CGPoint(x: 0.0, y: -0.04),
                    mouthOverride: 0.46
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
    @ObservedObject var state: AppState
    @ObservedObject var navigation: SettingsNavigationState
    var onCompactTitleChange: ((Bool) -> Void)? = nil

    @State private var selectedIDs: Set<String> = []
    @State private var selectedPayload: SelectedHarnessesPayload = SelectedHarnessesPayload()
    @State private var isLoadingSelection: Bool = false
    @State private var selectionStatusNote: String? = nil

    @State private var activeKindFilter: String? = nil
    @State private var searchQuery: String = ""
    @State private var expandedItemID: String? = nil
    @State private var locallyReadyItemIDs: Set<String> = []

    // Optional Context Pointers per expanded item (~/.xdive/harness-overrides.json)
    @State private var contextModeDraft: String = "none"
    @State private var contextPointersDraft: [PeerContextPointer] = []
    @State private var newPointerURIDraft: String = ""
    @State private var contextSaveNote: String? = nil

    // Section 3: Add Custom Harness / Engine
    @State private var customName: String = ""
    @State private var customKind: String = "turn"
    @State private var customDialect: String = ""
    @State private var customEndpointOrCommand: String = ""
    @State private var customDefaultModel: String = ""
    @State private var customAPIKeyEnv: String = ""
    @State private var customAPIKeySecret: String = ""
    @State private var customSubmitting: Bool = false
    @State private var customStatusMessage: String? = nil
    @State private var customStatusIsError: Bool = false

    // Section 4: Import Catalog Pack
    @State private var importURLDraft: String = ""
    @State private var importJSONDraft: String = ""
    @State private var importSubmitting: Bool = false
    @State private var importStatusMessage: String? = nil
    @State private var importStatusIsError: Bool = false

    private var effectiveCatalog: PeerCatalogPayload {
        if let live = state.peerCatalog, !live.groups.isEmpty {
            return live
        }
        return AppState.fallbackPeerCatalogFromLocalFiles()
    }

    private var catalogGroups: [PeerCatalogGroup] {
        effectiveCatalog.groups
    }

    private var allItems: [PeerCatalogItem] {
        catalogGroups.flatMap(\.items)
    }

    private var detectedItems: [PeerCatalogItem] {
        let ready = allItems.filter { isItemReady($0) }
        return ready.isEmpty ? Array(allItems.prefix(8)) : ready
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
            selectedHarnessesSection
            allHarnessesAndEnginesSection
            addCustomHarnessSection
            importCatalogPackSection
        }
        .onAppear {
            syncFilterFromNavigation()
            Task { @MainActor in
                await reloadAll()
            }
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

    @MainActor
    private func reloadAll() async {
        isLoadingSelection = true
        await state.refreshPeerCatalog()
        let saved = await state.fetchSelectedHarnesses()
        selectedPayload = saved
        let savedSet = saved.allSelectedIDs
        if savedSet.isEmpty {
            let catalogMarked = Set(allItems.filter { $0.selected == true }.map(\.id))
            if !catalogMarked.isEmpty {
                selectedIDs = catalogMarked
            } else {
                selectedIDs = Set(allItems.filter { isItemReady($0) }.map(\.id))
            }
        } else {
            selectedIDs = savedSet
        }
        isLoadingSelection = false
    }

    // MARK: - Section 1: Selected Harnesses (Onboarding-parity multi-select)

    private var selectedHarnessesSection: some View {
        SettingsSection(title: "Selected harnesses") {
            SettingsRow(
                title: "Quick-picker harnesses",
                subtitle: selectionStatusNote ?? "\(selectedIDs.count) selected across streaming and turn-based peers",
                help: SettingsHelpCatalog.agentHarnesses
            ) {
                HStack(spacing: 8) {
                    Button("Select all") {
                        selectedIDs = Set(detectedItems.map(\.id))
                        persistSelectedHarnesses()
                    }
                    .buttonStyle(SecondaryButton())
                    .disabled(detectedItems.isEmpty)

                    Button("Rescan") {
                        Task { @MainActor in
                            await reloadAll()
                        }
                    }
                    .buttonStyle(SecondaryButton())
                }
            }

            if detectedItems.isEmpty {
                SettingsRow(title: "No harnesses detected yet") {
                    Text("Use Rescan or Import below")
                        .font(T.caption)
                        .foregroundStyle(P.ink3)
                }
            } else {
                ForEach(detectedItems) { item in
                    let isOn = selectedIDs.contains(item.id)
                    HStack(spacing: Theme.Space.s12) {
                        ProviderLogoView(provider: item.provider ?? item.id, size: 17)
                            .frame(width: 24, height: 24)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(item.name)
                                .font(.system(size: 13, weight: .medium))
                                .foregroundStyle(P.ink)
                                .lineLimit(1)
                            Text(item.harnessKind.isEmpty ? "harness" : item.harnessKind)
                                .font(T.caption)
                                .foregroundStyle(P.ink3)
                                .lineLimit(1)
                        }
                        Spacer(minLength: Theme.Space.s12)
                        Button {
                            if isOn {
                                selectedIDs.remove(item.id)
                            } else {
                                selectedIDs.insert(item.id)
                            }
                            persistSelectedHarnesses()
                        } label: {
                            CanopySwitchTrack(isOn: isOn)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Include \(item.name) in quick-picker")
                        .accessibilityValue(isOn ? "On" : "Off")
                    }
                    .padding(.horizontal, SettingsMetrics.rowHorizontalPadding)
                    .padding(.vertical, 9)
                    .frame(minHeight: SettingsMetrics.rowMinHeight)
                }
            }
        }
    }

    private func persistSelectedHarnesses() {
        var turnIDs: [String] = []
        var streamIDs: [String] = []
        var otherIDs: [String] = []
        for item in allItems where selectedIDs.contains(item.id) {
            let k = item.harnessKind.lowercased()
            if k == "stream" || k.contains("stream") || k.contains("realtime") || k.contains("duplex") {
                streamIDs.append(item.id)
            } else if k == "turn" || k.isEmpty {
                turnIDs.append(item.id)
            } else {
                otherIDs.append(item.id)
            }
        }
        // Preserve any IDs not currently in catalog
        let known = Set(allItems.map(\.id))
        for id in selectedIDs where !known.contains(id) {
            otherIDs.append(id)
        }
        let hidden = allItems.map(\.id).filter { !selectedIDs.contains($0) }
        let payload = SelectedHarnessesPayload(
            schemaVersion: 1,
            completedOnboardingMultiselect: true,
            selectedTurnIDs: turnIDs.sorted(),
            selectedStreamIDs: streamIDs.sorted(),
            selectedIDs: Array(selectedIDs).sorted(),
            hiddenIDs: hidden,
            importedCatalogPacks: selectedPayload.importedCatalogPacks
        )
        selectedPayload = payload
        Task { @MainActor in
            let ok = await state.saveSelectedHarnesses(payload)
            selectionStatusNote = ok ? "Saved (\(selectedIDs.count) selected)" : "Could not save selection"
        }
    }

    // MARK: - Section 2: All Harnesses & Engines (Open-DATA Kind Filter + Inline Setup + Context Pointers)

    private var allHarnessesAndEnginesSection: some View {
        SettingsSection(title: "All harnesses & engines") {
            VStack(alignment: .leading, spacing: 10) {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        kindFilterChip(kind: nil, label: "All (\(allItems.count))")
                        ForEach(catalogGroups) { group in
                            kindFilterChip(kind: group.kind, label: "\(group.label) (\(group.items.count))")
                        }
                    }
                }

                ScreenLookTextField(
                    placeholder: "Filter harnesses by name, kind, or protocol",
                    text: $searchQuery
                )
                .accessibilityLabel("Filter harnesses")
            }
            .padding(.horizontal, SettingsMetrics.rowHorizontalPadding)
            .padding(.vertical, 10)

            if filteredItems.isEmpty {
                SettingsRow(title: "No matching harnesses") {
                    if activeKindFilter != nil || !searchQuery.isEmpty {
                        Button("Show all") {
                            activeKindFilter = nil
                            navigation.harnessKindFilter = nil
                            searchQuery = ""
                        }
                        .buttonStyle(SecondaryButton())
                    }
                }
            } else {
                ForEach(filteredItems) { item in
                    catalogItemExpandedRow(item)
                }
            }
        }
    }

    private func kindFilterChip(kind: String?, label: String) -> some View {
        let isSelected = activeKindFilter == kind
        return Button {
            withAnimation(Theme.Motion.snappy) {
                activeKindFilter = kind
                navigation.harnessKindFilter = kind
            }
        } label: {
            Text(label)
                .font(.system(size: 11.5, weight: isSelected ? .semibold : .medium))
                .foregroundStyle(isSelected ? P.ink : P.ink2)
                .padding(.horizontal, 10)
                .frame(height: 26)
                .background {
                    if isSelected {
                        TactileButtonFace(primary: false, pressed: false, cornerRadius: Theme.Radius.chip)
                    } else {
                        RoundedRectangle(cornerRadius: Theme.Radius.chip, style: .continuous)
                            .fill(P.glassWell)
                    }
                }
        }
        .buttonStyle(TactilePressStyle())
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    @ViewBuilder
    private func catalogItemExpandedRow(_ item: PeerCatalogItem) -> some View {
        let ready = isItemReady(item)
        let isExpanded = expandedItemID == item.id

        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: Theme.Space.s12) {
                ProviderLogoView(provider: item.provider ?? item.id, size: 17)
                    .frame(width: 24, height: 24)
                VStack(alignment: .leading, spacing: 2) {
                    Text(item.name)
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(ready ? P.ink : P.ink2)
                        .lineLimit(1)
                    let metaParts = [
                        item.harnessKind,
                        item.protocolDialect,
                        item.defaultModel,
                    ].compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
                    if !metaParts.isEmpty {
                        Text(metaParts.joined(separator: " · "))
                            .font(T.caption)
                            .foregroundStyle(P.ink3)
                            .lineLimit(1)
                    }
                }
                Spacer(minLength: Theme.Space.s8)

                HStack(spacing: 6) {
                    Circle()
                        .fill(ready ? P.landed : P.ink3.opacity(0.4))
                        .frame(width: 6, height: 6)
                    Text(ready ? "Ready" : (item.billingTier == "paid" ? "Key" : "Setup"))
                        .font(T.caption)
                        .foregroundStyle(ready ? P.ink2 : P.ink3)
                }

                Button {
                    withAnimation(Theme.Motion.snappy) {
                        if isExpanded {
                            expandedItemID = nil
                        } else {
                            expandedItemID = item.id
                            loadContextEditor(for: item)
                        }
                    }
                } label: {
                    HStack(spacing: 4) {
                        Text(isExpanded ? "Done" : "Configure")
                        Image(systemName: isExpanded ? "chevron.up" : "chevron.down")
                            .font(.system(size: 9, weight: .semibold))
                    }
                }
                .buttonStyle(SecondaryButton())
            }

            if isExpanded {
                InlineHarnessSetupDrawer(
                    item: item,
                    state: state,
                    onRefreshCatalog: { await state.refreshPeerCatalog() },
                    onKeySaved: { account in state.keySaved(account: account) },
                    onBecameReady: {
                        withAnimation(Theme.Motion.snappy) {
                            _ = locallyReadyItemIDs.insert(item.id)
                        }
                    }
                )

                contextPointersEditor(for: item)
            }
        }
        .padding(.horizontal, SettingsMetrics.rowHorizontalPadding)
        .padding(.vertical, 10)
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
                Text("Optional context pointers")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(P.ink)
                Spacer(minLength: 8)
                SettingsSegmentedControl(
                    selection: $contextModeDraft,
                    options: [
                        ("none", "None (0 bytes)"),
                        ("pointer", "Pointer file or URL"),
                        ("room_shared", "Room shared"),
                    ],
                    accessibilityLabel: "Context pointer mode"
                )
                .frame(width: 320)
            }

            if contextModeDraft == "pointer" {
                if let slots = item.contextSlots, !slots.isEmpty {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 6) {
                            ForEach(slots, id: \.self) { slot in
                                Button {
                                    let uri = slot.hasPrefix("file://") || slot.hasPrefix("http") ? slot : "file://\(slot)"
                                    if !contextPointersDraft.contains(where: { $0.uri == uri }) {
                                        contextPointersDraft.append(PeerContextPointer(kind: "file", uri: uri, label: slot))
                                    }
                                } label: {
                                    Text("+ \(slot)")
                                        .font(.system(size: 10.5, design: .monospaced))
                                        .foregroundStyle(P.ink2)
                                        .padding(.horizontal, 8)
                                        .frame(height: 22)
                                        .glassControlFace(elevated: false, cornerRadius: Theme.Radius.chip)
                                }
                                .buttonStyle(TactilePressStyle())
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
                        GlassActionButton(icon: "xmark", tooltip: "Remove pointer") {
                            contextPointersDraft.removeAll { $0.id == pointer.id }
                        }
                    }
                }

                HStack(spacing: 8) {
                    ScreenLookTextField(
                        placeholder: "file:///path/to/brief.md or https://…",
                        text: $newPointerURIDraft,
                        monospaced: true,
                        onSubmit: appendPointerFromDraft
                    )
                    Button("Add") { appendPointerFromDraft() }
                        .buttonStyle(SecondaryButton())
                        .disabled(newPointerURIDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    Button("Browse…") { browsePointerFile() }
                        .buttonStyle(SecondaryButton())
                }
            }

            HStack(spacing: 8) {
                if let contextSaveNote {
                    Text(contextSaveNote)
                        .font(T.caption)
                        .foregroundStyle(P.landed)
                }
                Spacer(minLength: 4)
                Button("Save context pointers") {
                    saveContextPointers(for: item)
                }
                .buttonStyle(SecondaryButton())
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
        contextSaveNote = ok ? "Saved to ~/.xdive/harness-overrides.json" : "Could not save overrides."
    }

    // MARK: - Section 3: Add Custom Harness / Engine

    private var addCustomHarnessSection: some View {
        SettingsSection(title: "Add custom harness or engine") {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 8) {
                    ScreenLookTextField(placeholder: "Name (e.g. Local Duplex or Custom A2A)", text: $customName)
                        .accessibilityLabel("Custom harness name")
                    ScreenLookTextField(placeholder: "Kind (stream, turn, or any kind)", text: $customKind, monospaced: true)
                        .frame(width: 190)
                        .accessibilityLabel("Custom harness kind")
                }

                if !catalogGroups.isEmpty {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 6) {
                            ForEach(catalogGroups) { group in
                                Button {
                                    customKind = group.kind
                                } label: {
                                    Text(group.kind)
                                        .font(.system(size: 10.5, design: .monospaced))
                                        .foregroundStyle(customKind == group.kind ? P.ink : P.ink2)
                                        .padding(.horizontal, 8)
                                        .frame(height: 22)
                                        .glassControlFace(elevated: customKind == group.kind, cornerRadius: Theme.Radius.chip)
                                }
                                .buttonStyle(TactilePressStyle())
                            }
                        }
                    }
                }

                HStack(spacing: 8) {
                    ScreenLookTextField(placeholder: "Protocol / dialect (e.g. mcp, acp, uhp, a2a, ws)", text: $customDialect, monospaced: true)
                    ScreenLookTextField(placeholder: "Default model (optional)", text: $customDefaultModel, monospaced: true)
                }

                ScreenLookTextField(
                    placeholder: "Endpoint URL (https:// or ws://) or CLI command",
                    text: $customEndpointOrCommand,
                    monospaced: true
                )

                HStack(spacing: 8) {
                    ScreenLookTextField(
                        placeholder: "API Key Env Var (optional, e.g. MY_ADAPTER_KEY)",
                        text: $customAPIKeyEnv,
                        monospaced: true
                    )
                    ScreenLookTextField(
                        placeholder: "API Key (Keychain only, optional)",
                        text: $customAPIKeySecret,
                        monospaced: true,
                        isSecure: true
                    )
                }

                if let customStatusMessage {
                    Text(customStatusMessage)
                        .font(T.caption)
                        .foregroundStyle(customStatusIsError ? P.cutaway : P.landed)
                }

                HStack {
                    Text("Secrets are stored in macOS Keychain only — never written to JSON.")
                        .font(T.caption)
                        .foregroundStyle(P.ink3)
                    Spacer(minLength: 8)
                    Button(customSubmitting ? "Adding…" : "Add harness") {
                        submitCustomAdapter()
                    }
                    .buttonStyle(PrimaryButton())
                    .disabled(customSubmitting || customName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            .padding(.horizontal, SettingsMetrics.rowHorizontalPadding)
            .padding(.vertical, 12)
        }
    }

    private func submitCustomAdapter() {
        guard !customSubmitting else { return }
        let trimmedTarget = customEndpointOrCommand.trimmingCharacters(in: .whitespacesAndNewlines)
        let isURL = trimmedTarget.contains("://")
        let envVar = customAPIKeyEnv.trimmingCharacters(in: .whitespacesAndNewlines)
        let secret = customAPIKeySecret.trimmingCharacters(in: .whitespacesAndNewlines)

        if !secret.isEmpty {
            let account = envVar.isEmpty
                ? (customName.uppercased().replacingOccurrences(of: " ", with: "_") + "_API_KEY")
                : envVar
            guard KeychainStore.save(secret, account: account) else {
                customStatusMessage = "Could not save API key to Keychain."
                customStatusIsError = true
                return
            }
            state.keySaved(account: account)
            customAPIKeyEnv = account
        }

        let req = CustomAdapterRegistrationRequest(
            name: customName,
            harnessKind: customKind,
            protocolDialect: customDialect.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : customDialect.trimmingCharacters(in: .whitespacesAndNewlines),
            endpointURL: isURL ? trimmedTarget : nil,
            command: isURL || trimmedTarget.isEmpty ? nil : trimmedTarget,
            defaultModel: customDefaultModel.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : customDefaultModel.trimmingCharacters(in: .whitespacesAndNewlines),
            apiKeyEnv: customAPIKeyEnv.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : customAPIKeyEnv.trimmingCharacters(in: .whitespacesAndNewlines)
        )

        customSubmitting = true
        customStatusMessage = nil
        Task { @MainActor in
            let result = await state.registerCustomAdapter(req)
            customSubmitting = false
            customStatusMessage = result.message
            customStatusIsError = !result.ok
            if result.ok {
                customName = ""
                customDialect = ""
                customEndpointOrCommand = ""
                customDefaultModel = ""
                customAPIKeyEnv = ""
                customAPIKeySecret = ""
            }
        }
    }

    // MARK: - Section 4: Import Catalog Pack

    private var importCatalogPackSection: some View {
        SettingsSection(title: "Import catalog pack") {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 8) {
                    ScreenLookTextField(
                        placeholder: "Catalog pack URL (https://…/pack.json)",
                        text: $importURLDraft,
                        monospaced: true
                    )
                    Button("Choose file…") {
                        chooseCatalogPackFile()
                    }
                    .buttonStyle(SecondaryButton())
                }

                TextEditor(text: $importJSONDraft)
                    .font(.system(size: 11.5, design: .monospaced))
                    .foregroundStyle(P.ink)
                    .scrollContentBackground(.hidden)
                    .padding(8)
                    .frame(minHeight: 72, maxHeight: 110)
                    .background(
                        RoundedRectangle(cornerRadius: ScreenLookMetrics.cornerRadius, style: .continuous)
                            .fill(P.glassWell)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: ScreenLookMetrics.cornerRadius, style: .continuous)
                            .strokeBorder(P.glassBorder, lineWidth: 0.5)
                    )
                    .overlay(alignment: .topLeading) {
                        if importJSONDraft.isEmpty {
                            Text("Or paste catalog pack JSON here…")
                                .font(.system(size: 11.5, design: .monospaced))
                                .foregroundStyle(P.ink3)
                                .padding(.horizontal, 12)
                                .padding(.vertical, 10)
                                .allowsHitTesting(false)
                        }
                    }

                if let importStatusMessage {
                    Text(importStatusMessage)
                        .font(T.caption)
                        .foregroundStyle(importStatusIsError ? P.cutaway : P.landed)
                }

                HStack {
                    Text("Packs are declarative DATA only — raw secrets are automatically rejected.")
                        .font(T.caption)
                        .foregroundStyle(P.ink3)
                    Spacer(minLength: 8)
                    Button(importSubmitting ? "Importing…" : "Import pack") {
                        submitCatalogPackImport()
                    }
                    .buttonStyle(PrimaryButton())
                    .disabled(
                        importSubmitting
                            || (importURLDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                                && importJSONDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    )
                }
            }
            .padding(.horizontal, SettingsMetrics.rowHorizontalPadding)
            .padding(.vertical, 12)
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
        importJSONDraft = text
        importStatusMessage = nil
    }

    private func submitCatalogPackImport() {
        guard !importSubmitting else { return }
        importSubmitting = true
        importStatusMessage = nil
        let jsonText = importJSONDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        let urlText = importURLDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        Task { @MainActor in
            let result = await state.importCatalogPack(
                jsonText: jsonText.isEmpty ? nil : jsonText,
                url: urlText.isEmpty ? nil : urlText
            )
            importSubmitting = false
            importStatusMessage = result.message
            importStatusIsError = !result.ok
            if result.ok {
                importJSONDraft = ""
                importURLDraft = ""
            }
        }
    }
}
