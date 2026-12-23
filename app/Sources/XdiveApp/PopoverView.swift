import ScreenLookMacChrome
import XdiveClient
import XdiveCore
import SwiftUI

private struct PopoverShotStaticKey: EnvironmentKey { static let defaultValue = false }
extension EnvironmentValues {
    /// True only inside `ImageRenderer` screenshot captures where AppKit-backed views
    /// need deterministic frames. Always false in the live app.
    var popoverShotStatic: Bool {
        get { self[PopoverShotStaticKey.self] }
        set { self[PopoverShotStaticKey.self] = newValue }
    }
}

/// Resize edge/corner hit-target for user-resizable `PopoverPanel` (shared via `ScreenLookMacChrome`).
typealias PopoverResizeEdge = ScreenLookResizeEdge

/// Exact concentric corner geometry for the equal-peer room cards, composer tray,
/// mention dropdown, and decision actions. Every nested surface satisfies `R_outer - inset = R_inner`.
enum PopoverRoomMetrics {
    static let cardRadius: CGFloat = Theme.Radius.card // 12pt
    static let composerRailInset: CGFloat = 10
    static let composerTrayRadius: CGFloat = Theme.Radius.concentricOuter(inner: Theme.Radius.chip, inset: composerRailInset) // 16pt
    static let composerButtonRadius: CGFloat = Theme.Radius.concentricInner(outer: composerTrayRadius, inset: composerRailInset) // 6pt
    static let headerBadgeInset: CGFloat = 6
    static let headerBadgeRadius: CGFloat = Theme.Radius.concentricInner(outer: cardRadius, inset: headerBadgeInset) // 6pt
    static let mentionOuterRadius: CGFloat = Theme.Radius.card // 12pt
    static let mentionInset: CGFloat = 4
    static let mentionRowRadius: CGFloat = Theme.Radius.concentricInner(outer: mentionOuterRadius, inset: mentionInset) // 8pt
    static let decisionInset: CGFloat = 4
    static let decisionButtonRadius: CGFloat = Theme.Radius.concentricInner(outer: cardRadius, inset: decisionInset) // 8pt
}

/// Candidate item displayed inside the native Screen Look `@mention` picker above the room composer.
struct InlineMentionOption: Identifiable, Equatable, Sendable {
    let id: String
    let name: String
    let avatarKey: String
    let provider: String?
    let status: ActorAvatarStatus
    let subtitle: String?
}

/// Pure, deterministic `@mention` trigger detection, filtering, and insertion helper
/// for the inline Mac menu bar popover room composer.
enum InlineMentionParser {
    struct ActiveQuery: Equatable {
        let range: Range<String.Index>
        let query: String
    }

    /// Detects an active `@query` token at the trailing end of `text`
    /// (preceded by start-of-string or whitespace, up to 32 non-whitespace characters).
    static func activeQuery(in text: String) -> ActiveQuery? {
        guard !text.isEmpty else { return nil }
        var idx = text.endIndex
        var scanned = 0
        while idx > text.startIndex && scanned <= 33 {
            idx = text.index(before: idx)
            let ch = text[idx]
            if ch == "@" {
                if idx == text.startIndex || text[text.index(before: idx)].isWhitespace {
                    let queryStart = text.index(after: idx)
                    return ActiveQuery(range: idx..<text.endIndex, query: String(text[queryStart..<text.endIndex]))
                }
                return nil
            }
            if ch.isWhitespace {
                return nil
            }
            scanned += 1
        }
        return nil
    }

    /// Filters mention candidates case-insensitively by `name`, `provider`, or `subtitle`,
    /// ranking prefix matches first.
    static func filter(_ options: [InlineMentionOption], query: String) -> [InlineMentionOption] {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !needle.isEmpty else { return options }
        var prefixMatches: [InlineMentionOption] = []
        var substringMatches: [InlineMentionOption] = []
        for option in options {
            let nameLower = option.name.lowercased()
            let providerLower = (option.provider ?? "").lowercased()
            let subLower = (option.subtitle ?? "").lowercased()
            if nameLower.hasPrefix(needle) {
                prefixMatches.append(option)
            } else if nameLower.contains(needle) || providerLower.contains(needle) || subLower.contains(needle) {
                substringMatches.append(option)
            }
        }
        return prefixMatches + substringMatches
    }

    /// Inserts `@Name ` cleanly into `text`, replacing any active `@query` token at the end.
    static func insert(_ option: InlineMentionOption, into text: String) -> String {
        let token = "@\(option.name) "
        if let active = activeQuery(in: text) {
            var next = text
            next.replaceSubrange(active.range, with: token)
            return next
        }
        if text.isEmpty {
            return token
        }
        if text.last?.isWhitespace == true {
            return text + token
        }
        return text + " " + token
    }

    /// Appends an `@` trigger token (with a leading space when following non-whitespace text)
    /// unless an active `@query` is already open.
    static func insertTrigger(into text: String) -> String {
        if activeQuery(in: text) != nil {
            return text
        }
        if text.isEmpty || text.last?.isWhitespace == true {
            return text + "@"
        }
        return text + " @"
    }
}

/// Open-DATA peer kind filter and voice-modality ordering (zero closed vendor/kind enums).
enum RoomKindFilter {
    /// Collects every distinct non-empty `harness_kind` declared by active room peers or the peer catalog.
    static func availableKinds(actors: [ActorSeen], catalog: PeerCatalogPayload?) -> [String] {
        var seen = Set<String>()
        var kinds: [String] = []
        func append(_ raw: String?) {
            guard let raw else { return }
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return }
            let folded = trimmed.lowercased()
            if seen.insert(folded).inserted {
                kinds.append(trimmed)
            }
        }
        for actor in actors {
            append(actor.harnessKind)
        }
        if let groups = catalog?.groups {
            for group in groups {
                append(group.kind)
                for item in group.items {
                    append(item.harnessKind)
                }
            }
        }
        return kinds
    }

    /// Resolves a human-friendly label for an open-DATA kind or plainspeak interaction type (`type:<id>`).
    static func displayLabel(for kind: String, catalog: PeerCatalogPayload?) -> String {
        let lower = kind.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if lower.hasPrefix("type:") {
            let typeID = String(lower.dropFirst("type:".count))
            if let match = ActorCapabilities.sixInteractionTypes.first(where: { $0.id == typeID }) {
                return match.label
            }
        }
        if let group = catalog?.groups.first(where: { $0.kind.lowercased() == lower }),
           !group.label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return group.label
        }
        return kind
            .replacingOccurrences(of: "-", with: " ")
            .replacingOccurrences(of: "_", with: " ")
            .capitalized
    }

    /// Filters actors by an open-DATA `harness_kind` or plainspeak interaction type (`type:<id>`; `nil` = all).
    static func filter(_ actors: [ActorSeen], selectedKind: String?) -> [ActorSeen] {
        guard let selected = selectedKind?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !selected.isEmpty else {
            return actors
        }
        if selected.hasPrefix("type:") {
            let typeID = String(selected.dropFirst("type:".count))
            return actors.filter { ActorCapabilities.interactionType(for: $0).id == typeID }
        }
        return actors.filter { actor in
            actor.harnessKind?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == selected
        }
    }

    /// Stably partitions live-stream-capable peers to the top when `mode == .liveDuplex`.
    static func orderedForVoiceMode(
        _ actors: [ActorSeen],
        mode: VoiceCaptureMode,
        policy: ModalityRoutingPolicy = .default
    ) -> [ActorSeen] {
        guard mode == .liveDuplex else { return actors }
        let streaming = actors.filter { ActorCapabilities.supportsLiveStream($0, policy: policy) }
        let turnOnly = actors.filter { !ActorCapabilities.supportsLiveStream($0, policy: policy) }
        return streaming + turnOnly
    }
}

/// Pure message coalescer, filler filter, and local `h:mm a` wall-clock formatter for `Room messages`.
enum RoomMessageCoalescer {
    static let sameSpeakerMergeWindowSeconds: TimeInterval = 45.0
    static let liveBurstCollapseThreshold: Int = 4
    static let fillerOnlyWords: Set<String> = [
        "so", "um", "uh", "hmm", "okay", "like", "and", "well", "actually",
    ]
    static let internalAckPrefixes: [String] = ["Sent to ", "Heard · "]

    struct CoalescedMessage: Identifiable, Equatable, Sendable {
        let id: String
        let isUser: Bool
        let senderName: String
        var text: String
        let timestamp: Date
        let modality: String
        var partial: Bool
        var turnCount: Int
    }

    private static let localTimeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "h:mm a"
        return f
    }()

    /// Formats a local wall-clock timestamp (e.g. `1:24 PM`).
    static func formattedLocalTime(_ date: Date, timeZone: TimeZone = .current) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = timeZone
        f.dateFormat = "h:mm a"
        return f.string(from: date)
    }

    /// True when `text` consists solely of a lone conversational filler token (e.g. `"So"`, `"Um..."`).
    static func isFillerOnly(_ text: String) -> Bool {
        let stripped = text
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: .punctuationCharacters)
            .lowercased()
        guard !stripped.isEmpty else { return true }
        return fillerOnlyWords.contains(stripped)
    }

    /// Cleans one message body, dropping internal acks and lone filler bubbles.
    static func sanitize(_ rawText: String, isUser: Bool, modality: String) -> String? {
        var text = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        if !isUser {
            for prefix in internalAckPrefixes where text.hasPrefix(prefix) {
                return nil
            }
        }
        if text.hasPrefix("(already started:"), let closeIdx = text.firstIndex(of: ")") {
            text = String(text[text.index(after: closeIdx)...]).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard !text.isEmpty else { return nil }
        if isUser && modality == "voice" && isFillerOnly(text) {
            return nil
        }
        return text
    }

    /// Coalesces consecutive same-speaker turns within `mergeWindowSeconds` (default 45s).
    static func coalesce(
        _ messages: [RoomChatMessage],
        mergeWindowSeconds: TimeInterval = sameSpeakerMergeWindowSeconds
    ) -> [CoalescedMessage] {
        var out: [CoalescedMessage] = []
        var lastTimestampByIndex: [Int: Date] = [:]

        for msg in messages {
            guard let cleanText = sanitize(msg.text, isUser: msg.isUser, modality: msg.modality) else {
                continue
            }
            let rawSender = (msg.speakerName?.isEmpty == false ? msg.speakerName! : msg.senderName)
            let sender = msg.isUser
                ? "You"
                : ActiveActors.shortName(for: rawSender.isEmpty ? "Peer" : rawSender)

            if let lastIdx = out.indices.last,
               out[lastIdx].isUser == msg.isUser,
               out[lastIdx].senderName.caseInsensitiveCompare(sender) == .orderedSame {
                let prevTime = lastTimestampByIndex[lastIdx] ?? out[lastIdx].timestamp
                if abs(msg.timestamp.timeIntervalSince(prevTime)) <= mergeWindowSeconds {
                    if !out[lastIdx].text.hasSuffix(cleanText) {
                        out[lastIdx].text += "\n" + cleanText
                    }
                    out[lastIdx].partial = out[lastIdx].partial || msg.partial
                    out[lastIdx].turnCount += 1
                    lastTimestampByIndex[lastIdx] = msg.timestamp
                    continue
                }
            }

            let nextIdx = out.count
            out.append(
                CoalescedMessage(
                    id: msg.id,
                    isUser: msg.isUser,
                    senderName: sender,
                    text: cleanText,
                    timestamp: msg.timestamp,
                    modality: msg.modality,
                    partial: msg.partial,
                    turnCount: 1
                )
            )
            lastTimestampByIndex[nextIdx] = msg.timestamp
        }
        return out
    }
}

/// Menu-bar popover: ultra-calm, zero-repetition Liquid Glass command jewel.
/// Default width 360, user-resizable across `340...640` × `260...840`.
struct PopoverView: View {
    /// Default horizontal width when no custom user width is saved.
    static let fixedWidth: CGFloat = 548
    /// User-resizable width bounds (`480...700`).
    static let minWidth: CGFloat = 480
    static let maxWidth: CGFloat = 700
    /// User-resizable height bounds (`260...840`).
    static let minHeight: CGFloat = 260
    static let maxHeight: CGFloat = 840
    /// Hard compact ceiling when auto-sizing without a custom height.
    static let maxCompactHeight: CGFloat = 420
    /// Expanded ceiling when the inline room view is open without a custom height.
    static let maxExpandedChatHeight: CGFloat = 520
    /// Continuous corner radius of the unified popover card silhouette.
    static let cornerRadius: CGFloat = PopoverBubbleShape.defaultCornerRadius
    /// Height of the seamless top arrow caret pointing at the menu-bar icon.
    static let arrowHeight: CGFloat = PopoverBubbleShape.defaultArrowHeight

    static func clampedWidth(_ width: CGFloat) -> CGFloat {
        min(maxWidth, max(minWidth, width.rounded()))
    }

    static func clampedHeight(_ height: CGFloat, screenLimit: CGFloat? = nil) -> CGFloat {
        let ceiling = min(maxHeight, screenLimit ?? maxHeight)
        return min(ceiling, max(minHeight, height.rounded()))
    }

    /// Single source of truth for popover vertical height ceiling shared by `showCommandBox()`,
    /// `repositionPopover()`, and `PopoverView.effectiveMaxHeight`.
    static func maxHeightCeiling(
        screenMaxHeight: CGFloat,
        expandedSectionOpen: Bool,
        customHeight: CGFloat?
    ) -> CGFloat {
        if expandedSectionOpen, let customHeight {
            return clampedHeight(customHeight, screenLimit: screenMaxHeight)
        }
        let cap = expandedSectionOpen ? maxExpandedChatHeight : maxCompactHeight
        return min(screenMaxHeight, cap)
    }

    /// Clean human-readable idle duration label (e.g., `"Idle · 5m ago"`).
    static func formattedIdleLabel(seconds: Double?) -> String? {
        guard let seconds, seconds.isFinite, seconds >= 0 else { return nil }
        if seconds < 60 {
            return "Idle · just now"
        }
        let minutes = Int(seconds / 60)
        if minutes < 60 {
            return "Idle · \(minutes)m ago"
        }
        let hours = Int(seconds / 3600)
        return "Idle · \(hours)h ago"
    }

    /// Returns the harness-owned session title when distinct from the peer's call-name.
    static func cleanedSessionTitle(for actor: ActorSeen) -> String? {
        guard let raw = actor.sessionTitle?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty else {
            return nil
        }
        let short = ActiveActors.shortName(for: actor.name).trimmingCharacters(in: .whitespacesAndNewlines)
        if raw.caseInsensitiveCompare(short) == .orderedSame
            || raw.caseInsensitiveCompare(actor.name.trimmingCharacters(in: .whitespacesAndNewlines)) == .orderedSame {
            return nil
        }
        return raw
    }

    @ObservedObject var state: AppState
    @ObservedObject private var soundEngine: SoundFeedbackEngine = .shared
    @ObservedObject private var cursorVisibility: AgentCursorVisibilityStore = .shared
    @StateObject private var hoverPopoverGroup = ScreenLookHoverPopoverGroup()
    var openSettings: () -> Void = {}
    var openHarnessesSettings: ((String?) -> Void)? = nil
    var openGuide: () -> Void = {}
    /// The tallest the box may be on the screen it opens on (`CommandBox.maxHeight`);
    /// nil for previews and `--shot` renders.
    var maximumHeight: CGFloat?
    /// Step trace is collapsed by default so the active card reads cleanly in 0.5 seconds.
    var initialStepsExpanded: Bool = false
    /// Optional initial expanded state (kept for caller compatibility).
    var initialRoomChatExpanded: Bool = false
    /// Optional initial `+ Add Peer` launcher state for deterministic screenshots and tests.
    var initialAddPeerExpanded: Bool = false
    /// Optional initial `+ Add Peer` tab kind (`catalog.groups[i].kind` or `"__custom__"`).
    var initialAddPeerTab: String? = nil
    /// Optional initial selected catalog item id inside `+ Add Peer`.
    var initialSelectedCatalogItemID: String? = nil
    /// Optional initial `@mention` picker state for deterministic screenshots and tests.
    var initialMentionPickerOpen: Bool = false
    /// Optional initial inline chat draft for deterministic screenshots and tests.
    var initialInlineChatDraft: String = ""
    /// Optional explicit width override (e.g., live user drag-resize width).
    var preferredWidth: CGFloat? = nil
    /// Optional explicit height override (e.g., live user drag-resize height).
    var preferredHeight: CGFloat? = nil
    /// Whether to include the seamless top arrow caret (true in the menu-bar popover
    /// and screenshots; false in the detached floating panel).
    var showArrow: Bool = true
    /// Horizontal center of the top arrow caret in local coordinates (`0...activeWidth`).
    /// `nil` centers the caret at `activeWidth / 2`.
    var arrowOffsetX: CGFloat? = nil
    /// True when detached from the menu bar into a sleek floating glass panel.
    var isFloating: Bool = false
    /// True while dragging a floating panel inside the menu-bar snap-to-redock zone.
    var isNearRedockZone: Bool = false
    /// Toggle between docked (`menu_bar`) and floating (`floating`) placement.
    var onToggleDock: (() -> Void)? = nil
    /// Screen-space header drag callbacks (`NSEvent.mouseLocation`) for tear-off & floating move.
    var onHeaderDragChanged: ((CGPoint) -> Void)? = nil
    var onHeaderDragEnded: (() -> Void)? = nil
    /// Screen-space edge/corner drag callbacks (`NSEvent.mouseLocation`) for live user resizing.
    var onResizeChanged: ((PopoverResizeEdge, CGPoint) -> Void)? = nil
    var onResizeEnded: (() -> Void)? = nil
    var onResetSize: (() -> Void)? = nil
    /// Notifies the panel controller when the inline `@mention` picker opens/closes so `Esc` closes the menu first.
    var onMentionPickerOpenChanged: ((Bool) -> Void)? = nil
    var registerDismissMentionPicker: ((@escaping () -> Void) -> Void)? = nil
    /// Opens the `1 / K / All` live actor surface viewer window for the given actors (empty = all active).
    var onOpenSurfaceViewer: (([ActorSeen]) -> Void)? = nil

    @ViewState private var activityHeight: CGFloat = 0
    @ViewState private var middleContentHeight: CGFloat = 0
    @ViewState private var chatThreadHeight: CGFloat = 92
    @ViewState private var isChatNearBottom: Bool = true
    @ViewState private var smoothScrollTask: Task<Void, Never>? = nil
    @ViewState private var stepsExpanded: Bool
    @ViewState private var coordinatorChatExpanded: Bool
    @ViewState private var inlineChatDraft: String
    @ViewState private var mentionPickerForcedOpen: Bool
    @ViewState private var mentionPickerSuppressed: Bool = false
    @ViewState private var mentionHighlightedIndex: Int = 0
    @ViewState private var mentionHoveredIndex: Int? = nil
    @ViewState private var composerCancelHovered = false
    @ViewState private var composerDoneHovered = false
    @ViewState private var composerMentionHovered = false
    @ViewState private var composerMicHovered = false
    @ViewState private var resizeGripHovered = false
    @ViewState private var focusedActorID: String?
    @ViewState private var targetedActorIDs: [String] = []
    @ViewState private var savedTurnTargets: [String]? = nil
    @ViewState private var selectedKindFilter: String? = nil
    @ViewState private var liveBurstExpanded: Bool = false
    @ViewState private var inlineRenamingActorID: String? = nil
    @ViewState private var inlineRenameDraft: String = ""
    @ViewState private var stepsHovered = false
    @ViewState private var showAddPeerLauncher: Bool
    @ViewState private var showRoomSwitcherCard: Bool = false
    @ViewState private var inviteCopied = false
    @ViewState private var inviteHovered = false
    @ViewState private var handHovered = false
    @ViewState private var dropsHovered = false
    @ViewState private var filterHovered = false
    @ViewState private var showShareQRPopover = false
    @ViewState private var dropTargetActor: ActorSeen? = nil
    @ViewState private var quickDropText: String = ""
    @ViewState private var quickDropSending = false
    @ViewState private var installedHarnesses: [InstalledHarnessItem] = []
    @ViewState private var loadingHarnesses = false
    @ViewState private var harnessesByActorID: [String: [InstalledHarnessItem]] = [:]
    @ViewState private var loadingHarnessesActorIDs: Set<String> = []
    @ViewState private var messageExpanded = false
    @ViewState private var multiMessageExpanded = false
    @ViewState private var micMuteHovered = false
    @ViewState private var speakerMixerHovered = false
    @FocusState private var inlineComposerFocused: Bool
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.popoverShotStatic) private var shotStatic

    init(
        state: AppState,
        openSettings: @escaping () -> Void = {},
        openHarnessesSettings: ((String?) -> Void)? = nil,
        openGuide: @escaping () -> Void = {},
        maximumHeight: CGFloat? = nil,
        initialStepsExpanded: Bool = false,
        initialRoomChatExpanded: Bool = false,
        initialAddPeerExpanded: Bool = false,
        initialAddPeerTab: String? = nil,
        initialSelectedCatalogItemID: String? = nil,
        initialMentionPickerOpen: Bool = false,
        initialInlineChatDraft: String = "",
        preferredWidth: CGFloat? = nil,
        preferredHeight: CGFloat? = nil,
        showArrow: Bool = true,
        arrowOffsetX: CGFloat? = nil,
        isFloating: Bool = false,
        isNearRedockZone: Bool = false,
        onToggleDock: (() -> Void)? = nil,
        onHeaderDragChanged: ((CGPoint) -> Void)? = nil,
        onHeaderDragEnded: (() -> Void)? = nil,
        onResizeChanged: ((PopoverResizeEdge, CGPoint) -> Void)? = nil,
        onResizeEnded: (() -> Void)? = nil,
        onResetSize: (() -> Void)? = nil,
        onMentionPickerOpenChanged: ((Bool) -> Void)? = nil,
        registerDismissMentionPicker: ((@escaping () -> Void) -> Void)? = nil,
        onOpenSurfaceViewer: (([ActorSeen]) -> Void)? = nil
    ) {
        self.state = state
        self.openSettings = openSettings
        self.openHarnessesSettings = openHarnessesSettings
        self.openGuide = openGuide
        self.maximumHeight = maximumHeight
        self.initialStepsExpanded = initialStepsExpanded
        self.initialRoomChatExpanded = initialRoomChatExpanded
        self.initialAddPeerExpanded = initialAddPeerExpanded
        self.initialAddPeerTab = initialAddPeerTab
        self.initialSelectedCatalogItemID = initialSelectedCatalogItemID
        self.initialMentionPickerOpen = initialMentionPickerOpen
        self.initialInlineChatDraft = initialInlineChatDraft
        self.preferredWidth = preferredWidth
        self.preferredHeight = preferredHeight
        self.showArrow = showArrow
        self.arrowOffsetX = arrowOffsetX
        self.isFloating = isFloating
        self.isNearRedockZone = isNearRedockZone
        self.onToggleDock = onToggleDock
        self.onHeaderDragChanged = onHeaderDragChanged
        self.onHeaderDragEnded = onHeaderDragEnded
        self.onResizeChanged = onResizeChanged
        self.onResizeEnded = onResizeEnded
        self.onResetSize = onResetSize
        self.onMentionPickerOpenChanged = onMentionPickerOpenChanged
        self.registerDismissMentionPicker = registerDismissMentionPicker
        self.onOpenSurfaceViewer = onOpenSurfaceViewer
        _stepsExpanded = ViewState(initialValue: initialStepsExpanded)
        _coordinatorChatExpanded = ViewState(initialValue: initialRoomChatExpanded)
        _showAddPeerLauncher = ViewState(initialValue: initialAddPeerExpanded || state.addPeerLauncherOpen)
        _inlineChatDraft = ViewState(initialValue: initialInlineChatDraft)
        _mentionPickerForcedOpen = ViewState(initialValue: initialMentionPickerOpen)
    }

    /// Active horizontal width (`340...640`, defaulting to `360` when untouched).
    var activeWidth: CGFloat {
        Self.clampedWidth(preferredWidth ?? state.popoverCustomWidth ?? Self.fixedWidth)
    }

    /// Explicit user-resized height (`260...840`, clamped to display `maximumHeight`), or `nil` for auto-size.
    /// Never stretches compact/idle/live popover into a giant empty gap when no expandable drawer is open.
    var activeCustomHeight: CGFloat? {
        guard coordinatorChatExpanded || showAddPeerLauncher || hasActivity else { return nil }
        guard let raw = preferredHeight ?? state.popoverCustomHeight else { return nil }
        return Self.clampedHeight(raw, screenLimit: maximumHeight)
    }

    /// Effective vertical ceiling when hosted in the menu-bar popover or floating panel.
    var effectiveMaxHeight: CGFloat? {
        guard let screenMax = maximumHeight else {
            return activeCustomHeight
        }
        return Self.maxHeightCeiling(
            screenMaxHeight: screenMax,
            expandedSectionOpen: coordinatorChatExpanded || showAddPeerLauncher,
            customHeight: preferredHeight ?? state.popoverCustomHeight
        )
    }

    private var connectedActorNames: Set<String> {
        state.connectedActorNames
    }

    private var liveAgents: ActiveActors.Strip {
        ActiveActors.strip(from: state.visibleRoomActors, connectedNames: connectedActorNames)
    }

    private var hasConnectedLiveAgents: Bool {
        !liveAgents.visible.isEmpty || !state.connectedActorNames.isEmpty
    }

    private var hasActivity: Bool {
        (state.answerIsProblem && state.answer != nil) || state.current != nil
    }

    private var isLiveOn: Bool { state.voiceCaptureMode == .liveDuplex || state.live }

    private var isActivelyEngaged: Bool {
        state.listening || isLiveOn || state.voiceCaptureMode != .idle || state.menuBarActivity.isActive
    }

    private var focusedActor: ActorSeen? {
        guard targetedActorIDs.count <= 1, let id = focusedActorID else { return nil }
        return liveAgents.visible.first(where: { $0.id == id })
    }

    private var targetedActors: [ActorSeen] {
        guard !targetedActorIDs.isEmpty else { return [] }
        let byID = Dictionary(uniqueKeysWithValues: liveAgents.visible.map { ($0.id, $0) })
        return targetedActorIDs.compactMap { byID[$0] }
    }

    static func syncTargetedActorsPayload(_ ids: [String]) -> [String: Any] {
        [
            "op": "set_targeted_actors",
            "targeted_actor_ids": ids,
        ]
    }

    private func syncTargetedActorsToBrain(_ ids: [String]) {
        let socketPath = state.controlSocketPath
        let send = state.controlSocketSend
        let payload = Self.syncTargetedActorsPayload(ids)
        Task {
            _ = try? await send(socketPath, payload, 4.0)
        }
    }

    private func clearTargets() {
        withAnimation(Theme.Motion.snappy) {
            targetedActorIDs = []
            focusedActorID = nil
            messageExpanded = false
            multiMessageExpanded = false
        }
        syncTargetedActorsToBrain([])
    }

    private func sendMessage(to actors: [ActorSeen], text: String) async -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !actors.isEmpty else { return false }
        let socketPath = state.controlSocketPath
        let payload: [String: Any] = [
            "op": "actor_steer",
            "targeted_actor_ids": actors.map(\.id),
            "text": trimmed,
            "modality": "text",
        ]
        let reply = try? await state.controlSocketSend(socketPath, payload, 5.0)
        return (reply?["ok"] as? Bool) ?? false
    }

    private func copyInviteAndAttach() {
        state.copyInviteAndAttachToCall()
        withAnimation(Theme.Motion.snappy) {
            inviteCopied = true
        }
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(1500))
            withAnimation(Theme.Motion.snappy) {
                inviteCopied = false
            }
        }
    }

    private func loadInstalledHarnesses(for actor: ActorSeen, forceRefresh: Bool = false) {
        if !forceRefresh, let cached = state.peekCachedHarnesses(for: actor) {
            harnessesByActorID[actor.id] = cached
            installedHarnesses = cached
            loadingHarnesses = false
            return
        }
        loadingHarnesses = true
        loadingHarnessesActorIDs.insert(actor.id)
        Task { @MainActor in
            defer {
                loadingHarnesses = false
                loadingHarnessesActorIDs.remove(actor.id)
            }
            let items = await state.cachedHarnesses(for: actor, forceRefresh: forceRefresh)
            harnessesByActorID[actor.id] = items
            installedHarnesses = items
        }
    }

    private func harnesses(for actor: ActorSeen) -> [InstalledHarnessItem] {
        if let perActor = harnessesByActorID[actor.id] {
            return perActor
        }
        if let cached = state.peekCachedHarnesses(for: actor) {
            return cached
        }
        return installedHarnesses
    }

    private func openPrimaryHarness(for actor: ActorSeen) {
        hoverPopoverGroup.dismiss(id: "open-in-\(actor.id)", recordWarmTimestamp: false)
        if let top = harnesses(for: actor).first {
            openActor(actor, in: top)
            return
        }
        Task { @MainActor in
            let items = await state.cachedHarnesses(for: actor)
            harnessesByActorID[actor.id] = items
            installedHarnesses = items
            if let top = items.first {
                openActor(actor, in: top)
            }
        }
    }

    private func focusChatHere(for actor: ActorSeen) {
        hoverPopoverGroup.dismissAll(recordWarmTimestamp: false)
        withAnimation(Theme.Motion.snappy) {
            targetedActorIDs = [actor.id]
            focusedActorID = actor.id
        }
        syncTargetedActorsToBrain([actor.id])
        NSApp.activate(ignoringOtherApps: true)
        if let panel = NSApp.windows.first(where: { $0 is PopoverPanel && $0.isVisible }) {
            panel.makeKeyAndOrderFront(nil)
        }
        inlineComposerFocused = true
    }

    private func toggleFavoriteHarness(_ harnessID: String, for actor: ActorSeen) {
        var list = harnesses(for: actor)
        guard let idx = list.firstIndex(where: { $0.id == harnessID }) else { return }
        list[idx].isFavorite.toggle()
        harnessesByActorID[actor.id] = list
        installedHarnesses = list
        let favorites = list.filter(\.isFavorite).map(\.id)
        let order = list.map(\.id)
        state.saveHarnessOpenPrefs(favorites: favorites, order: order)
    }

    private func reorderHarnesses(_ orderedIDs: [String], for actor: ActorSeen) {
        hoverPopoverGroup.isInteracting = true
        let current = harnesses(for: actor)
        let byID = Dictionary(uniqueKeysWithValues: current.map { ($0.id, $0) })
        let reordered = orderedIDs.compactMap { byID[$0] }
        let remaining = current.filter { !orderedIDs.contains($0.id) }
        let next = reordered + remaining
        harnessesByActorID[actor.id] = next
        installedHarnesses = next
        let favorites = next.filter(\.isFavorite).map(\.id)
        state.saveHarnessOpenPrefs(favorites: favorites, order: next.map(\.id))
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(250))
            hoverPopoverGroup.isInteracting = false
        }
    }

    private func openActor(_ actor: ActorSeen, in harness: InstalledHarnessItem) {
        state.openActor(actor, in: harness)
    }

    private func sendMessage(to actor: ActorSeen, text: String) async -> Bool {
        await state.steerActor(actor, text: text)
    }

    private func removePeer(for actor: ActorSeen) {
        let nextTargets = targetedActorIDs.filter { $0 != actor.id }
        withAnimation(Theme.Motion.snappy) {
            targetedActorIDs = nextTargets
            focusedActorID = (nextTargets.count == 1) ? nextTargets.first : nil
            messageExpanded = false
            multiMessageExpanded = false
        }
        syncTargetedActorsToBrain(nextTargets)
        Task { @MainActor in
            let removed = await state.stopPeer(peerID: actor.id)
            if !removed {
                state.leaveCall(for: actor)
            }
        }
    }

    private func leaveCall(for actor: ActorSeen) {
        removePeer(for: actor)
    }

    /// The controller for the popover or the floating window. AppKit places
    /// the popover from the view's size when the controller is attached, so
    /// the measured size is set first: a size that changed after placing
    /// pushed the box past the screen edge or under the menu bar (#854, #1007).
    func makeController() -> NSHostingController<PopoverView> {
        let host = NSHostingController(rootView: self)
        host.sizingOptions = [.preferredContentSize]
        host.view.setFrameSize(host.preferredContentSize)
        return host
    }

    @ViewBuilder
    private var middleContent: some View {
        VStack(spacing: 10) {
            equalPeerRoomMiddleContent

            if let decision = state.pendingDecisions.first {
                peerDecisionCard(decision)
            }

            if let note = state.brainNote, state.status != .connected, !hasConnectedLiveAgents {
                brainProblem(note)
            }

            if let note = state.talkMovedNote ?? state.shortcutNote {
                shortcutNotice(note, dismissable: state.talkMovedNote != nil)
            }
            if let note = state.updateNote {
                updateNotice(note)
            }

            if hasActivity {
                activity
            }
        }
    }

    @ViewBuilder
    private var adaptiveMiddleSection: some View {
        let measured = middleContent
            .onGeometryChange(for: CGFloat.self, of: { $0.size.height }) { h in
                if abs(middleContentHeight - h) > 0.5 {
                    middleContentHeight = h
                }
            }
        if let maxH = effectiveMaxHeight, !shotStatic {
            let arrowH: CGFloat = showArrow ? Self.arrowHeight : 0
            // Exact top+bottom chrome around `adaptiveMiddleSection` so overflowing content
            // settles cleanly at `effectiveMaxHeight` without clipping or dead voids.
            let bottomChrome: CGFloat = hasActivity ? 0 : (liveAgents.visible.isEmpty ? 50 : 108)
            let chromeHeight: CGFloat = arrowH + 32 + 28 + 10 + 26 + 10 + 10 + bottomChrome
            let maxMiddle = max(100, (maxH - chromeHeight).rounded(.down))
            if middleContentHeight > maxMiddle {
                ScrollView(.vertical, showsIndicators: true) {
                    measured
                }
                .scrollBounceBehavior(.basedOnSize)
                .frame(height: maxMiddle)
            } else {
                measured
            }
        } else {
            measured
        }
    }

    var body: some View {
        let _ = state.screenLookRevision
        let width = activeWidth
        let customHeight = activeCustomHeight
        let activeArrowHeight: CGFloat = showArrow ? Self.arrowHeight : 0
        let bubbleShape = PopoverBubbleShape(
            cornerRadius: Self.cornerRadius,
            arrowWidth: PopoverBubbleShape.defaultArrowWidth,
            arrowHeight: activeArrowHeight,
            arrowOffsetX: arrowOffsetX
        )

        let cardBody = VStack(spacing: 10) {
            header

            roomToolbarRow

            adaptiveMiddleSection

            if !liveAgents.visible.isEmpty && !hasActivity {
                peerComposerSection
            } else if !hasActivity {
                askField
            }

            footer
        }
        .padding(.top, activeArrowHeight + 16)
        .padding(.horizontal, 16)
        .padding(.bottom, 16)
        .frame(width: width, alignment: .top)
        .frame(height: customHeight, alignment: .top)
        .background {
            ZStack(alignment: .top) {
                popoverGlassBacking

                // Continuous optical prism refraction flowing smoothly from the triangle
                // tip (y = 0) down through the header and softly fading to 0 around y = 140pt.
                // Never clipped internally — the outer PopoverBubbleShape is the single clip.
                prismaticEdgeRefraction(width: width)
                    .frame(width: width)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
        .background(alignment: .top) {
            if !shotStatic && onHeaderDragChanged != nil {
                ScreenLookPopoverDragHandle(
                    isFloating: isFloating,
                    onDragChanged: onHeaderDragChanged,
                    onDragEnded: onHeaderDragEnded
                )
                .frame(width: width, height: activeArrowHeight + 8)
            }
        }

        Group {
            if customHeight != nil {
                cardBody
                    .frame(width: width, alignment: .top)
                    .frame(maxHeight: effectiveMaxHeight, alignment: .top)
            } else {
                cardBody
                    .frame(width: width, alignment: .top)
                    .frame(maxHeight: effectiveMaxHeight, alignment: .top)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .clipShape(bubbleShape)
        .overlay(
            bubbleShape
                .inset(by: 0.75)
                .strokeBorder(popoverSpecularRim, lineWidth: 0.75)
                .allowsHitTesting(false)
        )
        .overlay(
            bubbleShape
                .strokeBorder(isNearRedockZone ? P.canopy.opacity(0.85) : P.glassBorder, lineWidth: isNearRedockZone ? 1.5 : 0.75)
                .allowsHitTesting(false)
        )
        .overlay(alignment: .top) {
            if isNearRedockZone {
                Text("Release to dock")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(P.buttonPrimaryText)
                    .padding(.horizontal, 8)
                    .frame(height: 18)
                    .background(Capsule().fill(P.canopy))
                    .padding(.top, 4)
                    .allowsHitTesting(false)
                    .transition(.opacity)
            }
        }
        .overlay(alignment: .bottom) {
            if let toast = state.openInToast, !toast.isEmpty {
                Text(toast)
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(P.ink)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(Capsule().fill(P.popoverGlassBacking))
                    .overlay(Capsule().strokeBorder(P.glassBorder, lineWidth: 0.5))
                    .padding(.bottom, 8)
                    .allowsHitTesting(false)
                    .transition(.opacity)
            }
        }
        .overlay(alignment: .bottomTrailing) {
            if onResizeChanged != nil || customHeight != nil || width != Self.fixedWidth {
                PopoverResizeCornerGlyph(
                    hovered: resizeGripHovered,
                    restingColor: P.ink3.opacity(0.45),
                    hoveredColor: P.ink2.opacity(0.85)
                )
                .padding(.trailing, 8)
                .padding(.bottom, 8)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
            }
        }
        .overlay {
            if !shotStatic, let onResizeChanged {
                PopoverResizeHandlesOverlay(
                    topInset: activeArrowHeight + 14,
                    onResizeChanged: onResizeChanged,
                    onResizeEnded: onResizeEnded,
                    onResetSize: onResetSize,
                    onCornerHoverChanged: { resizeGripHovered = $0 }
                )
            }
        }
        .contentShape(bubbleShape)
        .animation(.easeOut(duration: 0.18), value: stepsExpanded)
        .animation(Theme.Motion.snappy, value: coordinatorChatExpanded)
        .animation(Theme.Motion.snappy, value: focusedActorID)
        .onAppear {
            registerDismissMentionPicker? {
                dismissMentionPicker()
            }
            onMentionPickerOpenChanged?(isMentionPickerVisible)
            state.setRoomChatExpanded(coordinatorChatExpanded)
        }
        .onDisappear {
            hoverPopoverGroup.dismissAll(recordWarmTimestamp: false)
        }
        .onChange(of: isMentionPickerVisible) { _, open in
            onMentionPickerOpenChanged?(open)
        }
        .onChange(of: coordinatorChatExpanded) { _, expanded in
            state.setRoomChatExpanded(expanded)
        }
        .onChange(of: state.dictationDraftText) { _, nextDraft in
            guard !nextDraft.isEmpty else { return }
            inlineChatDraft = nextDraft
        }
        .onChange(of: state.dictationFinalEvent) { _, event in
            guard let event else { return }
            let clean = event.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !clean.isEmpty else { return }
            inlineChatDraft = clean
            if event.autoSend {
                sendInlineChatMessage(clean)
                inlineChatDraft = ""
            } else {
                inlineComposerFocused = true
            }
        }
        .onChange(of: state.voiceCaptureMode) { oldMode, newMode in
            if newMode == .liveDuplex && oldMode != .liveDuplex {
                savedTurnTargets = targetedActorIDs
                let streamingIDs = Set(liveAgents.visible.filter { ActorCapabilities.supportsLiveStream($0) }.map(\.id))
                let filtered = targetedActorIDs.filter { streamingIDs.contains($0) }
                if filtered != targetedActorIDs {
                    targetedActorIDs = filtered
                    focusedActorID = (filtered.count == 1) ? filtered.first : nil
                    syncTargetedActorsToBrain(filtered)
                }
            } else if oldMode == .liveDuplex && newMode != .liveDuplex, let restored = savedTurnTargets {
                savedTurnTargets = nil
                let visibleIDs = Set(liveAgents.visible.map(\.id))
                let pruned = TeammatesSelection.prune(restored, keeping: visibleIDs)
                targetedActorIDs = pruned
                focusedActorID = (pruned.count == 1) ? pruned.first : nil
                syncTargetedActorsToBrain(pruned)
            }
        }
        .popover(item: $dropTargetActor, arrowEdge: .bottom) { target in
            quickDropPopoverView(for: target)
        }
    }

    private var dropsInboxPopoverView: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Drops inbox")
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(P.ink)
                Spacer()
                Button {
                    Task { _ = await state.refreshDropsInbox() }
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(P.ink2)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Refresh drops inbox")
            }

            if state.dropsInbox.isEmpty {
                Text("No waiting drops right now.")
                    .font(.system(size: 11.5))
                    .foregroundStyle(P.ink3)
                    .padding(.vertical, 8)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(state.dropsInbox) { drop in
                            HStack(alignment: .top, spacing: 8) {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(drop.senderDisplayName)
                                        .font(.system(size: 11.5, weight: .semibold))
                                        .foregroundStyle(P.ink)
                                    Text(drop.summaryText)
                                        .font(.system(size: 11))
                                        .foregroundStyle(P.ink2)
                                        .lineLimit(2)
                                }
                                Spacer(minLength: 4)
                                Button("Done") {
                                    Task { _ = await state.acknowledgeDrop(dropID: drop.id) }
                                }
                                .buttonStyle(SecondaryButton())
                                .fixedSize()
                                .accessibilityLabel("Acknowledge drop from \(drop.senderDisplayName)")
                            }
                            .padding(8)
                            .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(P.glassHover))
                        }
                    }
                }
                .frame(maxHeight: 220)
            }
        }
        .padding(12)
        .frame(width: 280)
        .background(P.surface)
    }

    private func quickDropPopoverView(for actor: ActorSeen) -> some View {
        let short = ActiveActors.shortName(for: actor.name)
        let label = short.isEmpty ? actor.name : short
        return VStack(alignment: .leading, spacing: 8) {
            Text("Drop to \(label)")
                .font(.system(size: 12.5, weight: .semibold))
                .foregroundStyle(P.ink)
            TextField("Write a quick note…", text: $quickDropText)
                .textFieldStyle(.roundedBorder)
                .font(.system(size: 12))
                .onSubmit {
                    submitQuickDrop(to: actor)
                }
            HStack {
                Spacer()
                Button("Cancel") {
                    dropTargetActor = nil
                }
                .buttonStyle(SecondaryButton())
                Button(quickDropSending ? "…" : "Drop") {
                    submitQuickDrop(to: actor)
                }
                .buttonStyle(PrimaryButton())
                .disabled(quickDropSending || quickDropText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(12)
        .frame(width: 260)
        .background(P.surface)
    }

    private func submitQuickDrop(to actor: ActorSeen) {
        let note = quickDropText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !note.isEmpty, !quickDropSending else { return }
        quickDropSending = true
        Task { @MainActor in
            let ok = await state.sendQuickDrop(to: actor, text: note)
            quickDropSending = false
            if ok {
                quickDropText = ""
                dropTargetActor = nil
            }
        }
    }

    /// Crisp high-contrast Liquid Glass backing spanning the entire unified
    /// `PopoverBubbleShape` (from the triangle apex at `y = 0` to the bottom edge)
    /// with a gentle continuous top-to-bottom depth gradient and zero interior seams.
    private var popoverGlassBacking: some View {
        let solid = Theme.Accessibility.reduceTransparency || Theme.Accessibility.increaseContrast
        return Group {
            if solid {
                P.surface
            } else {
                ZStack {
                    if !shotStatic {
                        PopoverVisualEffectBackdrop()
                    }
                    P.popoverGlassBacking
                    LinearGradient(
                        colors: colorScheme == .dark
                            ? [Color.white.opacity(0.05), Color.white.opacity(0.015), Color.clear]
                            : [Color.white.opacity(0.45), Color.white.opacity(0.12), Color.clear],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                }
            }
        }
    }

    /// Subtle inner top-edge specular catchlight that follows the unified
    /// `PopoverBubbleShape` contour up into the arrow tip and dissolves smoothly.
    private var popoverSpecularRim: LinearGradient {
        LinearGradient(
            stops: [
                .init(color: P.glassRim.opacity(colorScheme == .dark ? 0.55 : 0.85), location: 0.0),
                .init(color: P.glassRim.opacity(colorScheme == .dark ? 0.18 : 0.35), location: 0.18),
                .init(color: Color.clear, location: 0.42),
            ],
            startPoint: .top,
            endPoint: .bottom
        )
    }

    /// Continuous optical Liquid Glass prism refraction starting at `y = 0` (so warm
    /// light flows unbroken all the way into the rounded triangle tip) and feathering
    /// smoothly to 0.0 around `y = 140pt` with zero horizontal cut line.
    private func prismaticEdgeRefraction(width: CGFloat) -> some View {
        let boost: Double = isActivelyEngaged ? 1.0 : 0.65
        let scale = max(1.0, width / Self.fixedWidth)
        return ZStack(alignment: .top) {
            HStack(spacing: -26 * scale) {
                Ellipse()
                    .fill(P.prismWarm.opacity(boost))
                    .frame(width: 124 * scale, height: 76)
                    .blur(radius: 34)
                Ellipse()
                    .fill(P.prismCoral.opacity(boost))
                    .frame(width: 108 * scale, height: 72)
                    .blur(radius: 36)
                Ellipse()
                    .fill(P.prismViolet.opacity(boost))
                    .frame(width: 104 * scale, height: 74)
                    .blur(radius: 36)
                Ellipse()
                    .fill(P.prismCobalt.opacity(boost))
                    .frame(width: 120 * scale, height: 76)
                    .blur(radius: 34)
            }
            .offset(x: 8, y: -24)
        }
        .frame(width: width, height: 148, alignment: .top)
        .mask(
            LinearGradient(
                stops: [
                    .init(color: .black, location: 0.0),
                    .init(color: .black.opacity(0.92), location: 0.16),
                    .init(color: .black.opacity(0.46), location: 0.46),
                    .init(color: .black.opacity(0.10), location: 0.78),
                    .init(color: .clear, location: 1.0),
                ],
                startPoint: .top,
                endPoint: .bottom
            )
        )
        .drawingGroup()
    }

    private var activity: some View {
        VStack(spacing: 10) {
            if state.answerIsProblem, let a = state.answer {
                problemCard(a)
            }
            if let t = state.current {
                now(t)
            }
        }
    }

    var statusText: (word: String, color: Color, pulsing: Bool) {
        switch state.status {
        case .off:
            return hasConnectedLiveAgents ? ("Ready", P.landed, false) : ("Offline", P.ink3, false)
        case .connecting:
            return hasConnectedLiveAgents ? ("Ready", P.landed, false) : ("Connecting", P.ink2, true)
        case .unreachable:
            return hasConnectedLiveAgents ? ("Ready", P.landed, false) : ("Offline", P.cutaway, false)
        case .connected:
            let s = state.menuBarActivity.displayLabel
            switch s {
            case .idle: return ("Ready", P.landed, false)
            case .listening: return ("Listening", P.canopy, true)
            case .thinking: return ("Thinking", P.canopy, true)
            case .working: return ("Working", P.canopy, true)
            case .waiting: return ("Waiting", P.ink, true)
            case .paused: return ("Paused", P.ink3, false)
            case .error: return ("Error", P.cutaway, false)
            case .done: return ("Ready", P.landed, false)
            }
        }
    }

    // MARK: - Header (1 clean line: brand + quiet Party pill + utility icons; drag to tear off / redock)

    /// Plain human tooltip copy for the Show All / Hide All agent cursors header toggle.
    static func allCursorsTooltip(showAll: Bool) -> String {
        showAll ? "Hide all agent cursors" : "Show all agent cursors"
    }

    private func openSurfaceViewer(_ actors: [ActorSeen]) {
        if let onOpenSurfaceViewer {
            onOpenSurfaceViewer(actors)
        } else {
            state.onOpenSurfaceViewer?(actors)
        }
    }

    var header: some View {
        let status = statusText
        let showProblem = (state.status != .connected) || (state.menuBarActivity.displayLabel == .error)
        let partyDesc = state.partyPresence.currentDescriptor
        let partyTint: Color = {
            switch state.partyPresence.effectiveMode {
            case "open": return P.landed
            case "lock": return P.cutaway
            default: return P.ink2
            }
        }()
        let voiceMuted = state.voiceMuted || state.voiceVolume <= 0.001
        let sfxMuted = !soundEngine.enabled || soundEngine.packID == SoundFeedbackEngine.silentPackID || soundEngine.volume <= 0.001
        let allOutputMuted = voiceMuted && sfxMuted
        let soundActive = hoverPopoverGroup.activeID == "sound"
        let inviteActive = hoverPopoverGroup.activeID == "invite"
        let handActive = hoverPopoverGroup.activeID == "hand"
        let dropsActive = hoverPopoverGroup.activeID == "drops"
        let sfxMutedBinding = Binding<Bool>(
            get: { !soundEngine.enabled || soundEngine.packID == SoundFeedbackEngine.silentPackID || soundEngine.volume <= 0.001 },
            set: { nextMuted in
                soundEngine.enabled = !nextMuted
                if !nextMuted && soundEngine.packID == SoundFeedbackEngine.silentPackID {
                    soundEngine.packID = SoundFeedbackEngine.defaultPackID
                }
            }
        )

        return HStack(spacing: 5) {
            if showProblem {
                HStack(spacing: 4) {
                    Circle()
                        .fill(status.color)
                        .frame(width: 6, height: 6)
                        .accessibilityHidden(true)
                    Text(status.word)
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(P.ink2)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                }
                .fixedSize(horizontal: true, vertical: false)
                .xdiveTooltip(state.brainNote ?? "Not connected", visibleTriggerLabel: status.word)
                .accessibilityElement(children: .combine)
                .accessibilityLabel("Status: \(status.word)")
            }

            Color.clear
                .frame(minWidth: 16, maxWidth: .infinity, minHeight: 28, maxHeight: 28)
                .overlay {
                    if !shotStatic && onHeaderDragChanged != nil {
                        ScreenLookPopoverDragHandle(
                            isFloating: isFloating,
                            onDragChanged: onHeaderDragChanged,
                            onDragEnded: onHeaderDragEnded
                        )
                    }
                }

            HStack(spacing: 4) {
                // Invite (unified hover + direct-click popover)
                Button {
                    ensureInviteLinkReady()
                    hoverPopoverGroup.toggleClickPin(id: "invite")
                } label: {
                    inviteHeaderLabel(active: inviteActive)
                }
                .buttonStyle(TactilePressStyle())
                .fixedSize(horizontal: true, vertical: false)
                .onHover { hovering in
                    inviteHovered = hovering
                    if hovering {
                        ensureInviteLinkReady()
                    }
                }
                .screenLookHoverPopover(id: "invite", group: hoverPopoverGroup, arrowEdge: .top, enabled: !shotStatic, handlesTap: false) {
                    InviteHoverPopoverView(
                        surfaceShare: state.surfaceShare,
                        roomDisplayName: state.activeRoomDisplayName,
                        controlSocketPort: state.controlSocketPort,
                        inviteCopied: $inviteCopied,
                        showShareQRPopover: $showShareQRPopover
                    )
                }
                .accessibilityLabel(inviteCopied ? "Copied invite" : "Invite anyone to this room")

                // Hand / Screen access (unified hover + direct-click popover)
                if !showProblem {
                    Button {
                        hoverPopoverGroup.toggleClickPin(id: "hand")
                    } label: {
                        Image(systemName: partyDesc.symbol)
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(handHovered || handActive ? P.ink : partyTint)
                            .frame(width: 28, height: 28)
                            .glassControlFace(elevated: handActive, hovered: handHovered, cornerRadius: Theme.Radius.button)
                    }
                    .buttonStyle(TactilePressStyle(isIcon: true))
                    .onHover { handHovered = $0 }
                    .screenLookHoverPopover(id: "hand", group: hoverPopoverGroup, arrowEdge: .top, enabled: !shotStatic, handlesTap: false) {
                        PartyPresenceHoverContent(controller: state.partyPresence) {
                            hoverPopoverGroup.dismiss(id: "hand")
                        }
                    }
                    .accessibilityLabel("Screen access: \(partyDesc.plainLabel)")
                }

                // Drops inbox (unified hover + direct-click popover)
                Button {
                    if !shotStatic {
                        Task { _ = await state.refreshDropsInbox() }
                    }
                    hoverPopoverGroup.toggleClickPin(id: "drops")
                } label: {
                    ZStack(alignment: .topTrailing) {
                        Image(systemName: "tray")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(state.unreadDropsCount > 0 ? P.canopy : (dropsHovered || dropsActive ? P.ink : P.ink2))
                            .frame(width: 28, height: 28)
                            .glassControlFace(elevated: dropsActive, hovered: dropsHovered, cornerRadius: Theme.Radius.button)
                        if state.unreadDropsCount > 0 {
                            Text("\(min(state.unreadDropsCount, 99))")
                                .font(.system(size: 8.5, weight: .bold))
                                .foregroundStyle(Color.white)
                                .padding(.horizontal, 3.5)
                                .frame(minWidth: 13, minHeight: 13)
                                .background(Capsule().fill(P.canopy))
                                .offset(x: 2, y: -1)
                        }
                    }
                }
                .buttonStyle(TactilePressStyle(isIcon: true))
                .onHover { hovering in
                    dropsHovered = hovering
                    if hovering && !shotStatic {
                        Task { _ = await state.refreshDropsInbox() }
                    }
                }
                .screenLookHoverPopover(id: "drops", group: hoverPopoverGroup, arrowEdge: .top, enabled: !shotStatic, handlesTap: false) {
                    dropsInboxPopoverView
                }
                .accessibilityLabel(state.unreadDropsCount > 0 ? "Drops inbox, \(state.unreadDropsCount) unread" : "Drops inbox")

                // Sound mixer + per-peer mute toggles (unified hover + direct-click popover)
                Button {
                    hoverPopoverGroup.toggleClickPin(id: "sound")
                } label: {
                    Image(systemName: allOutputMuted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(allOutputMuted ? P.cutaway : (soundActive || speakerMixerHovered ? P.ink : P.ink2))
                        .frame(width: 28, height: 28)
                        .glassControlFace(elevated: soundActive || allOutputMuted, hovered: speakerMixerHovered, cornerRadius: Theme.Radius.button)
                }
                .buttonStyle(TactilePressStyle(isIcon: true))
                .onHover { speakerMixerHovered = $0 }
                .screenLookHoverPopover(id: "sound", group: hoverPopoverGroup, arrowEdge: .top, enabled: !shotStatic, handlesTap: false) {
                    ScreenLookAudioMixerPanel(
                        voiceMuted: $state.voiceMuted,
                        voiceVolume: $state.voiceVolume,
                        sfxMuted: sfxMutedBinding,
                        sfxVolume: $soundEngine.volume,
                        isSpeakingNow: speakingActor != nil,
                        onSkipCurrentReply: { state.stopSpeakingNow() },
                        peers: liveAgents.visible,
                        mutedActorIDs: state.mutedActorIDs,
                        onTogglePeerMute: { peerID in
                            if let peer = state.actors.first(where: { $0.id == peerID }) {
                                state.toggleMute(for: peer)
                            }
                        },
                        onInteractingChanged: { interacting in
                            hoverPopoverGroup.isInteracting = interacting
                        }
                    )
                    .frame(width: 276)
                }
                .accessibilityLabel("Adjust AI voice, sound effects, and peer mutes")

                // Mic Mute appears ONLY during active liveDuplex
                if state.voiceCaptureMode == .liveDuplex {
                    Button {
                        state.toggleMicMute()
                    } label: {
                        Image(systemName: state.isMicMuted ? "mic.slash.fill" : "mic.fill")
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundStyle(state.isMicMuted ? P.cutaway : (micMuteHovered ? P.ink : P.ink2))
                            .frame(width: 28, height: 28)
                            .glassControlFace(elevated: state.isMicMuted, hovered: micMuteHovered, cornerRadius: Theme.Radius.button)
                    }
                    .buttonStyle(TactilePressStyle())
                    .onHover { micMuteHovered = $0 }
                    .xdiveTooltip(Self.micMuteTooltip(isMicMuted: state.isMicMuted))
                    .accessibilityLabel(Self.micMuteTooltip(isMicMuted: state.isMicMuted))
                    .fixedSize()
                }

                CompactHeaderIconButton(
                    icon: cursorVisibility.showAllCursors ? "eye" : "eye.slash",
                    tooltip: Self.allCursorsTooltip(showAll: cursorVisibility.showAllCursors),
                    mutedAlert: !cursorVisibility.showAllCursors
                ) {
                    cursorVisibility.toggleShowAllCursors()
                }

                if !liveAgents.visible.isEmpty {
                    CompactHeaderIconButton(
                        icon: "square.grid.2x2",
                        tooltip: targetedActors.isEmpty ? "View all live actor surfaces" : "View \(targetedActors.count) selected actor surfaces"
                    ) {
                        openSurfaceViewer(targetedActors.isEmpty ? liveAgents.visible : targetedActors)
                    }
                }

                if let onToggleDock {
                    CompactHeaderIconButton(
                        icon: isFloating ? "pin.slash" : "pin",
                        tooltip: isFloating ? "Unpin & dock back to menu bar" : "Pin as floating panel",
                        isActive: isFloating
                    ) {
                        onToggleDock()
                    }
                }

                CompactHeaderIconButton(icon: "gearshape", tooltip: "Settings", shortcut: "⌘,", action: openSettings)
            }
            .fixedSize(horizontal: true, vertical: false)
        }
        .contentShape(Rectangle())
    }

    // MARK: - Equal-Peer Multiplayer Room (State A: 0 peers | State B: 1+ equal peers)

    static let mcpSetupCommand = "xdive-daemon mcp"

    /// Human-readable socket/MCP state for one peer row (never a fake timeout spinner).
    static func peerStatusLabel(for actor: ActorSeen, hasPendingDecision: Bool, connectedNames: Set<String>) -> String {
        if actor.speaking { return "Speaking" }
        if hasPendingDecision { return "Waiting on you" }
        if let work = actor.working_on?.trimmingCharacters(in: .whitespacesAndNewlines), !work.isEmpty {
            return "Active · \(work)"
        }
        if ActiveActors.isOnCall(actor, connectedNames: connectedNames) {
            return "Listening"
        }
        return "Idle"
    }

    /// Generic open-DATA subtitle shown beside each equal peer (zero closed vendor enums).
    static func peerSubtitle(for actor: ActorSeen) -> String {
        if let provider = ActiveActors.provider(for: actor, fallback: nil)?
            .trimmingCharacters(in: .whitespacesAndNewlines), !provider.isEmpty {
            let cleaned = provider
                .replacingOccurrences(of: "-", with: " ")
                .replacingOccurrences(of: "_", with: " ")
            if cleaned.lowercased() == "human" || cleaned.lowercased() == "person" {
                return "human · live"
            }
            return cleaned.prefix(1).uppercased() + cleaned.dropFirst()
        }
        if let model = actor.model?.trimmingCharacters(in: .whitespacesAndNewlines), !model.isEmpty {
            return model
        }
        if let kind = actor.harnessKind?.trimmingCharacters(in: .whitespacesAndNewlines), !kind.isEmpty {
            return kind
        }
        return actor.id.lowercased().hasPrefix("human") ? "human · live" : "MCP"
    }

    private var composerPlaceholder: String {
        let targets = targetedActors
        if targets.count == 1, let sole = targets.first {
            let short = ActiveActors.shortName(for: sole.name)
            return "Message \(short.isEmpty ? sole.name : short)…"
        }
        if targets.count >= 2 {
            return "Message \(targets.count) peers…"
        }
        return "Message everyone…"
    }

    private func togglePeerTarget(_ actor: ActorSeen, additive: Bool) {
        let baseTargets: [String] = {
            if !targetedActorIDs.isEmpty { return targetedActorIDs }
            if let focused = focusedActorID { return [focused] }
            return []
        }()
        let nextTargets = TeammatesSelection.apply(
            tappedID: actor.id,
            currentTargets: baseTargets,
            additive: additive
        )
        withAnimation(Theme.Motion.snappy) {
            targetedActorIDs = nextTargets
            focusedActorID = (nextTargets.count == 1) ? nextTargets.first : nil
        }
        syncTargetedActorsToBrain(nextTargets)
    }

    @ViewBuilder
    private var roomHeaderTitle: some View {
        let visibleCount = liveAgents.visible.count
        let titleText = state.rooms.count > 1
            ? "\(state.activeRoomDisplayName) · \(visibleCount)"
            : "Room · \(visibleCount) here"
        Button {
            withAnimation(Theme.Motion.snappy) {
                showRoomSwitcherCard.toggle()
            }
            if showRoomSwitcherCard {
                Task { @MainActor in
                    await state.refreshRooms()
                }
            }
        } label: {
            HStack(spacing: 4) {
                Text(titleText)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(P.ink2)
                    .lineLimit(1)
                Image(systemName: showRoomSwitcherCard ? "chevron.up" : "chevron.down")
                    .font(.system(size: 8.5, weight: .semibold))
                    .foregroundStyle(P.ink3)
            }
            .padding(.horizontal, 8)
            .frame(height: 24)
            .glassControlFace(elevated: showRoomSwitcherCard, cornerRadius: Theme.Radius.chip)
        }
        .buttonStyle(TactilePressStyle())
        .fixedSize(horizontal: true, vertical: false)
        .accessibilityLabel("Switch or create room")
    }

    @ViewBuilder
    private var roomSwitcherCard: some View {
        let roomsList = state.rooms.isEmpty
            ? [RoomSummary(id: "main", name: "Main", peerCount: liveAgents.visible.count, shared: state.surfaceShare.isSharing)]
            : state.rooms
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Text("Rooms")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(P.ink)
                Spacer(minLength: 4)
                Button {
                    withAnimation(Theme.Motion.snappy) {
                        showRoomSwitcherCard = false
                    }
                    state.promptCreateRoom()
                } label: {
                    HStack(spacing: 3) {
                        Image(systemName: "plus")
                            .font(.system(size: 9.5, weight: .semibold))
                        Text("New room")
                            .font(.system(size: 10.5, weight: .medium))
                    }
                    .foregroundStyle(P.ink)
                    .padding(.horizontal, 8)
                    .frame(height: 22)
                    .glassControlFace(elevated: true, cornerRadius: Theme.Radius.chip)
                }
                .buttonStyle(TactilePressStyle())
            }

            VStack(spacing: 2) {
                ForEach(roomsList) { room in
                    let isCurrent = room.id == state.activeRoomID
                    HStack(spacing: 6) {
                        Button {
                            withAnimation(Theme.Motion.snappy) {
                                targetedActorIDs = []
                                focusedActorID = nil
                                state.selectRoom(id: room.id)
                                showRoomSwitcherCard = false
                            }
                        } label: {
                            HStack(spacing: 8) {
                                Circle()
                                    .fill(isCurrent ? P.landed : P.ink3.opacity(0.3))
                                    .frame(width: 6, height: 6)
                                Text(room.name)
                                    .font(.system(size: 12, weight: isCurrent ? .semibold : .regular))
                                    .foregroundStyle(P.ink)
                                    .lineLimit(1)
                                Spacer(minLength: 4)
                                Text("\(room.peerCount)")
                                    .font(.system(size: 10.5, weight: .medium))
                                    .foregroundStyle(P.ink3)
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)

                        Button {
                            showRoomSwitcherCard = false
                            state.promptRenameRoom(room: room)
                        } label: {
                            Image(systemName: "pencil")
                                .font(.system(size: 10, weight: .medium))
                                .foregroundStyle(P.ink3)
                                .frame(width: 22, height: 22)
                                .glassControlFace(elevated: false, cornerRadius: Theme.Radius.chip)
                        }
                        .buttonStyle(TactilePressStyle(isIcon: true))
                        .xdiveTooltip("Rename \(room.name)")
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
                    .background(
                        RoundedRectangle(cornerRadius: PopoverRoomMetrics.decisionButtonRadius, style: .continuous)
                            .fill(isCurrent ? P.glassHover : Color.clear)
                    )
                }
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .glassControlFace(elevated: true, cornerRadius: PopoverRoomMetrics.cardRadius)
    }

    /// Hydrates an existing active room link first (zero redundant ScreenCaptureKit restart),
    /// and starts sharing only if no room link exists yet. Deduped via `surfaceShare.isBusy`.
    private func ensureInviteLinkReady() {
        guard !shotStatic else { return }
        let share = state.surfaceShare
        if share.isSharing, let existing = share.shareLink, !existing.isEmpty {
            return
        }
        guard !share.isBusy else { return }
        Task { @MainActor in
            await share.ensureShareLink()
        }
    }

    private func inviteHeaderLabel(active: Bool) -> some View {
        HStack(spacing: 4) {
            Image(systemName: inviteCopied ? "checkmark" : "paperplane")
                .font(.system(size: 10.5, weight: .semibold))
            Text(inviteCopied ? "Copied" : "Invite")
                .font(.system(size: 11, weight: .medium))
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
        }
        .foregroundStyle(inviteCopied ? P.landed : (active || inviteHovered ? P.ink : P.ink2))
        .padding(.horizontal, 9)
        .frame(height: 28)
        .glassControlFace(elevated: active, hovered: inviteHovered, cornerRadius: Theme.Radius.button)
        .contentShape(RoundedRectangle(cornerRadius: Theme.Radius.button, style: .continuous))
    }

    /// Coalesced, sanitized room messages (zero `"Sent to "` acks, zero lone fillers, 45s same-speaker merge).
    private var visibleRoomMessages: [RoomMessageCoalescer.CoalescedMessage] {
        RoomMessageCoalescer.coalesce(state.coordinatorMessages)
    }

    @ViewBuilder
    private var roomMessagesFeedSection: some View {
        let msgs = visibleRoomMessages
        let voiceCount = msgs.filter { $0.modality == "voice" }.count
        let shouldCollapseBurst = !liveBurstExpanded && voiceCount >= RoomMessageCoalescer.liveBurstCollapseThreshold && msgs.count > 3
        let displayedMsgs: [RoomMessageCoalescer.CoalescedMessage] = shouldCollapseBurst
            ? Array(msgs.suffix(3))
            : msgs
        let hiddenCount = max(0, msgs.count - displayedMsgs.count)

        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Text("Room messages (\(msgs.count))")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(P.ink)
                Spacer(minLength: 4)
                Button {
                    withAnimation(Theme.Motion.snappy) {
                        coordinatorChatExpanded = false
                    }
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(P.ink2)
                        .frame(width: 20, height: 20)
                        .glassControlFace(elevated: false, cornerRadius: Theme.Radius.chip)
                }
                .buttonStyle(TactilePressStyle(isIcon: true))
            }
            if msgs.isEmpty {
                Text("Messages from you and peers in this room appear here.")
                    .font(.system(size: 11, weight: .regular))
                    .foregroundStyle(P.ink3)
                    .padding(.vertical, 4)
            } else {
                ScrollView(.vertical, showsIndicators: true) {
                    VStack(alignment: .leading, spacing: 6) {
                        if hiddenCount > 0 {
                            Button {
                                withAnimation(Theme.Motion.snappy) {
                                    liveBurstExpanded = true
                                }
                            } label: {
                                HStack(spacing: 5) {
                                    Image(systemName: "waveform")
                                        .font(.system(size: 9.5, weight: .semibold))
                                        .foregroundStyle(P.canopy)
                                    Text("Earlier live session · \(hiddenCount) \(hiddenCount == 1 ? "turn" : "turns")")
                                        .font(.system(size: 10.5, weight: .medium))
                                        .foregroundStyle(P.ink2)
                                    Spacer(minLength: 4)
                                    Text("Show")
                                        .font(.system(size: 10, weight: .semibold))
                                        .foregroundStyle(P.canopy)
                                }
                                .padding(.horizontal, 9)
                                .padding(.vertical, 5)
                                .background(
                                    RoundedRectangle(cornerRadius: PopoverRoomMetrics.decisionButtonRadius, style: .continuous)
                                        .fill(P.glassWell)
                                )
                            }
                            .buttonStyle(.plain)
                        } else if liveBurstExpanded && voiceCount >= RoomMessageCoalescer.liveBurstCollapseThreshold {
                            Button {
                                withAnimation(Theme.Motion.snappy) {
                                    liveBurstExpanded = false
                                }
                            } label: {
                                Text("Collapse earlier live turns")
                                    .font(.system(size: 10, weight: .medium))
                                    .foregroundStyle(P.ink3)
                                    .padding(.horizontal, 4)
                            }
                            .buttonStyle(.plain)
                        }

                        ForEach(displayedMsgs) { msg in
                            let isMine = msg.isUser
                            let timeLabel = RoomMessageCoalescer.formattedLocalTime(msg.timestamp)
                            VStack(alignment: .leading, spacing: 2) {
                                HStack(spacing: 6) {
                                    Text(msg.senderName)
                                        .font(.system(size: 10, weight: .semibold))
                                        .foregroundStyle(isMine ? P.ink2 : P.landed)
                                    Spacer(minLength: 4)
                                    Text(timeLabel)
                                        .font(.system(size: 9.5, weight: .regular).monospacedDigit())
                                        .foregroundStyle(P.ink3)
                                }
                                Text(msg.text)
                                    .font(.system(size: 11.5, weight: .regular))
                                    .foregroundStyle(P.ink)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            .padding(.horizontal, 9)
                            .padding(.vertical, 6)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(
                                RoundedRectangle(cornerRadius: PopoverRoomMetrics.decisionButtonRadius, style: .continuous)
                                    .fill(P.glassWell)
                            )
                        }
                    }
                }
                .frame(maxHeight: 220)
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .glassControlFace(elevated: false, cornerRadius: PopoverRoomMetrics.cardRadius)
    }

    @ViewBuilder
    private var addPeerLauncherPanel: some View {
        AddPeerLauncherView(
            catalog: state.peerCatalog,
            activeRoomName: state.activeRoomDisplayName,
            mcpCommand: Self.mcpSetupCommand,
            initialTabKind: initialAddPeerTab,
            initialSelectedItemID: initialSelectedCatalogItemID,
            onOpenCustomSettings: { kind in
                (openHarnessesSettings ?? { _ in openSettings() })(kind)
            },
            onSpawn: { req in
                let spawned = await state.spawnPeer(req)
                return spawned != nil
            },
            onClose: {
                withAnimation(Theme.Motion.snappy) {
                    showAddPeerLauncher = false
                    state.addPeerLauncherOpen = false
                }
            }
        )
        .transition(.opacity)
    }

    /// Open-DATA Row-2 filter trigger + hover-popover listing `"All"` plus every declared `harness_kind`.
    @ViewBuilder
    private var kindFilterTrigger: some View {
        let kinds = RoomKindFilter.availableKinds(actors: liveAgents.visible, catalog: state.peerCatalog)
        let active = hoverPopoverGroup.activeID == "filter"
        let labelText: String = {
            guard let selectedKindFilter, !selectedKindFilter.isEmpty else { return "Filter" }
            return RoomKindFilter.displayLabel(for: selectedKindFilter, catalog: state.peerCatalog)
        }()

        Button {
            hoverPopoverGroup.toggleClickPin(id: "filter")
        } label: {
            HStack(spacing: 3.5) {
                Text(labelText)
                    .font(.system(size: 10.5, weight: selectedKindFilter == nil ? .medium : .semibold))
                    .foregroundStyle(selectedKindFilter == nil ? (filterHovered || active ? P.ink : P.ink2) : P.canopy)
                    .lineLimit(1)
                Image(systemName: "chevron.down")
                    .font(.system(size: 8, weight: .semibold))
                    .foregroundStyle(selectedKindFilter == nil ? P.ink3 : P.canopy)
            }
            .padding(.horizontal, 7)
            .frame(height: 24)
            .glassControlFace(elevated: active || selectedKindFilter != nil, hovered: filterHovered, cornerRadius: Theme.Radius.chip)
        }
        .buttonStyle(TactilePressStyle())
        .onHover { filterHovered = $0 }
        .screenLookHoverPopover(id: "filter", group: hoverPopoverGroup, arrowEdge: .top, enabled: !shotStatic, handlesTap: false) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Filter by how they work")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(P.ink3)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 2)

                kindFilterRow(label: "All", kind: nil)

                ForEach(ActorCapabilities.sixInteractionTypes) { interaction in
                    kindFilterRow(label: interaction.label, kind: "type:\(interaction.id)")
                }

                if !kinds.isEmpty {
                    Divider()
                        .padding(.vertical, 3)
                        .padding(.horizontal, 6)
                    ForEach(kinds, id: \.self) { kind in
                        kindFilterRow(
                            label: RoomKindFilter.displayLabel(for: kind, catalog: state.peerCatalog),
                            kind: kind
                        )
                    }
                }
            }
            .padding(4)
            .frame(width: 248)
        }
        .accessibilityLabel("Filter peers by kind: \(labelText)")
    }

    private func kindFilterRow(label: String, kind: String?) -> some View {
        let isSelected = selectedKindFilter?.lowercased() == kind?.lowercased()
        return Button {
            withAnimation(Theme.Motion.snappy) {
                selectedKindFilter = kind
            }
            hoverPopoverGroup.dismiss(id: "filter")
        } label: {
            HStack(spacing: 8) {
                Text(label)
                    .font(.system(size: 12, weight: isSelected ? .semibold : .regular))
                    .foregroundStyle(isSelected ? P.ink : P.ink2)
                    .lineLimit(1)
                Spacer(minLength: 4)
                if isSelected {
                    Image(systemName: "checkmark")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(P.canopy)
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .background(
                RoundedRectangle(cornerRadius: Theme.Radius.chip, style: .continuous)
                    .fill(isSelected ? P.glassHover : Color.clear)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    /// Pinned Row 2 toolbar: `[Room · N here ⌄] [+] [Filter ⌄]` — Spacer — `[Live/Talk] [💬 N] [All]`
    @ViewBuilder
    private var roomToolbarRow: some View {
        let visible = liveAgents.visible
        HStack(spacing: 6) {
            roomHeaderTitle

            Button {
                withAnimation(Theme.Motion.snappy) {
                    showAddPeerLauncher.toggle()
                    state.addPeerLauncherOpen = showAddPeerLauncher
                }
                if showAddPeerLauncher && state.peerCatalog == nil && state.decisionsTransport == nil && state.peerTransport == nil {
                    Task { @MainActor in
                        await state.refreshPeerCatalog()
                    }
                }
            } label: {
                Image(systemName: showAddPeerLauncher ? "xmark" : "plus")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(P.ink)
                    .frame(width: 24, height: 24)
                    .glassControlFace(elevated: showAddPeerLauncher, cornerRadius: Theme.Radius.chip)
            }
            .buttonStyle(TactilePressStyle(isIcon: true))
            .accessibilityLabel("Add peer")
            .xdiveTooltip("Add peer to room")

            kindFilterTrigger

            Spacer(minLength: 6)

            FooterLiveButton(
                icon: "waveform",
                label: isLiveOn ? "Live" : "Talk",
                active: isLiveOn,
                tooltip: Self.liveButtonTooltip(isLiveOn: isLiveOn)
            ) {
                state.setLive(!isLiveOn)
            }
            .fixedSize()

            if !visibleRoomMessages.isEmpty || coordinatorChatExpanded {
                Button {
                    withAnimation(Theme.Motion.snappy) {
                        coordinatorChatExpanded.toggle()
                    }
                } label: {
                    HStack(spacing: 3.5) {
                        Image(systemName: "bubble.left.and.bubble.right")
                            .font(.system(size: 9.5, weight: .semibold))
                        if !visibleRoomMessages.isEmpty {
                            Text("\(visibleRoomMessages.count)")
                                .font(.system(size: 10, weight: .semibold))
                        }
                    }
                    .foregroundStyle(coordinatorChatExpanded ? P.ink : P.ink2)
                    .padding(.horizontal, 8)
                    .frame(height: 24)
                    .glassControlFace(elevated: coordinatorChatExpanded, cornerRadius: Theme.Radius.chip)
                }
                .buttonStyle(TactilePressStyle())
                .accessibilityLabel(coordinatorChatExpanded ? "Hide room messages" : "Show room messages")
                .xdiveTooltip("Room messages")
            }

            if !visible.isEmpty {
                Button {
                    clearTargets()
                } label: {
                    Text(targetedActorIDs.isEmpty ? "All" : "All (\(targetedActorIDs.count) picked)")
                        .font(.system(size: 10.5, weight: targetedActorIDs.isEmpty ? .semibold : .medium))
                        .foregroundStyle(P.ink)
                        .padding(.horizontal, 8)
                        .frame(height: 24)
                        .glassControlFace(elevated: targetedActorIDs.isEmpty, cornerRadius: Theme.Radius.chip)
                }
                .buttonStyle(TactilePressStyle())
                .accessibilityLabel("Target all peers in room")
            }
        }
        .padding(.horizontal, 2)
    }

    @ViewBuilder
    private var equalPeerRoomMiddleContent: some View {
        let filtered = RoomKindFilter.filter(liveAgents.visible, selectedKind: selectedKindFilter)
        let visible = RoomKindFilter.orderedForVoiceMode(filtered, mode: state.voiceCaptureMode)
        let avatarKeys = Self.distinctAvatarKeys(for: visible)
        let pendingActorKeys = Set(state.pendingDecisions.flatMap { decision in
            [decision.madeBy, decision.workerID]
                .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
                .filter { !$0.isEmpty }
        })

        VStack(alignment: .leading, spacing: 6) {
            if showRoomSwitcherCard {
                roomSwitcherCard
            }

            if showAddPeerLauncher {
                addPeerLauncherPanel
            }

            if coordinatorChatExpanded {
                roomMessagesFeedSection
            }

            if visible.isEmpty {
                EmptyView()
            } else if visible.count <= 4 && !hasActivity {
                VStack(spacing: 0) {
                    ForEach(Array(visible.enumerated()), id: \.element.id) { index, actor in
                        let isTargeted = targetedActorIDs.contains(actor.id)
                        let hasPending = pendingActorKeys.contains(actor.id.lowercased())
                            || pendingActorKeys.contains(actor.name.lowercased())
                        let avatarKey = avatarKeys[actor.id] ?? Self.avatarIdentityKey(for: actor)

                        equalPeerRow(
                            actor: actor,
                            avatarKey: avatarKey,
                            isTargeted: isTargeted,
                            hasPendingDecision: hasPending
                        )

                        if index < visible.count - 1 {
                            Rectangle()
                                .fill(P.hairline)
                                .frame(height: 0.5)
                                .padding(.horizontal, 10)
                        }
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius: PopoverRoomMetrics.cardRadius, style: .continuous))
                .glassControlFace(elevated: false, cornerRadius: PopoverRoomMetrics.cardRadius)
            } else {
                TeammatesView(
                    actors: visible,
                    connectedNames: connectedActorNames,
                    attentionActorID: state.hasPendingApproval ? activeTaskActor?.id : nil,
                    focusedActorID: $focusedActorID,
                    targetedActorIDs: $targetedActorIDs,
                    showFocusedDetail: false,
                    installedHarnesses: installedHarnesses,
                    loadingHarnesses: loadingHarnesses,
                    inviteCopied: inviteCopied,
                    mutedActorIDs: state.mutedActorIDs,
                    isLiveDuplex: state.voiceCaptureMode == .liveDuplex,
                    onLoadHarnesses: { actor in loadInstalledHarnesses(for: actor) },
                    onOpenIn: { actor, harness in openActor(actor, in: harness) },
                    onSendMessage: { actor, text in await sendMessage(to: actor, text: text) },
                    onToggleMute: { actor in state.toggleMute(for: actor) },
                    onInvite: { _ in copyInviteAndAttach() },
                    onLeave: { removePeer(for: $0) },
                    onRename: { state.promptRenameActor($0) },
                    onRenameInline: { actor, nextName in
                        _ = state.renameActor(actor, to: nextName)
                    },
                    onSetRole: { state.promptSetPeerRole(for: $0) },
                    onClearRole: { actor in
                        Task { @MainActor in
                            await state.setPeerRole(peerID: actor.id, role: nil)
                        }
                    },
                    onRequestOpenIn: { actor in
                        loadInstalledHarnesses(for: actor)
                        openPrimaryHarness(for: actor)
                    },
                    onRequestMessage: { actor in
                        focusChatHere(for: actor)
                    },
                    onSelectTargets: { nextTargets in
                        syncTargetedActorsToBrain(nextTargets)
                    },
                    onViewSurface: { actor in
                        openSurfaceViewer([actor])
                    },
                    onViewAllSurfaces: {
                        openSurfaceViewer(visible)
                    }
                )
            }

            if isLiveOn && !hasStreamingVoicePeer && !visible.isEmpty {
                HStack(spacing: 5) {
                    Circle()
                        .fill(P.canopy.opacity(0.75))
                        .frame(width: 5, height: 5)
                        .accessibilityHidden(true)
                    Text("No live-listening peer in room · click + to add one")
                        .font(.system(size: 10.5, weight: .regular))
                        .foregroundStyle(P.ink3)
                        .lineLimit(1)
                }
                .padding(.horizontal, 4)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Peers in room")
    }

    private var hasStreamingVoicePeer: Bool {
        liveAgents.visible.contains { ActorCapabilities.supportsLiveStream($0) }
    }

    private func equalPeerRow(
        actor: ActorSeen,
        avatarKey: String,
        isTargeted: Bool,
        hasPendingDecision: Bool
    ) -> some View {
        let shortName = ActiveActors.shortName(for: actor.name)
        let displayName = shortName.isEmpty ? actor.name : shortName
        let provider = ActiveActors.provider(for: actor, fallback: nil)
        let hm = ActiveActors.harnessAndModel(for: actor)
        let sessionTitle = Self.cleanedSessionTitle(for: actor)
        let isRenamingThisRow = inlineRenamingActorID == actor.id
        let roleTag = actor.ephemeralRole?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let turnOnlyDisabled = (state.voiceCaptureMode == .liveDuplex) && !ActorCapabilities.supportsLiveStream(actor)

        let lineTwoStatus: String = {
            if turnOnlyDisabled {
                return "Turn-only"
            }
            if actor.speaking { return "Speaking" }
            if hasPendingDecision { return "Waiting on you" }
            if let work = actor.working_on?.trimmingCharacters(in: .whitespacesAndNewlines), !work.isEmpty {
                return work
            }
            if let idle = Self.formattedIdleLabel(seconds: actor.idleSeconds) {
                return idle
            }
            if ActiveActors.isOnCall(actor, connectedNames: connectedActorNames) {
                return "Listening"
            }
            return "Idle"
        }()

        let isActiveDot = actor.speaking || hasPendingDecision || ActiveActors.isOnCall(actor, connectedNames: connectedActorNames)
        let statusColor: Color = {
            if turnOnlyDisabled { return P.ink3 }
            if actor.speaking { return P.canopy }
            if hasPendingDecision { return P.hold }
            if isActiveDot { return P.landed }
            return P.ink3
        }()
        let openInID = "open-in-\(actor.id)"

        return HStack(spacing: 8) {
            Button {
                let additive = !NSEvent.modifierFlags.intersection([.shift, .command]).isEmpty
                togglePeerTarget(actor, additive: additive)
            } label: {
                HStack(spacing: 8) {
                    Circle()
                        .fill(statusColor)
                        .frame(width: 6, height: 6)
                        .accessibilityHidden(true)

                    AmbientActorIdentityStack(
                        actorId: avatarKey,
                        size: 22,
                        status: ActiveActors.status(for: actor, needsAttention: hasPendingDecision),
                        speechLevel: actor.speaking ? state.overlay.model.audioMeter.level : 0,
                        provider: provider,
                        harness: hm.harness,
                        model: hm.model
                    )

                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 4) {
                            if isRenamingThisRow {
                                TextField("Name", text: $inlineRenameDraft)
                                    .textFieldStyle(.plain)
                                    .font(.system(size: 12.5, weight: .semibold))
                                    .foregroundStyle(P.ink)
                                    .padding(.horizontal, 5)
                                    .padding(.vertical, 1)
                                    .background(
                                        RoundedRectangle(cornerRadius: 4, style: .continuous)
                                            .fill(P.glassWell)
                                    )
                                    .frame(maxWidth: 128)
                                    .onSubmit {
                                        let trimmed = inlineRenameDraft.trimmingCharacters(in: .whitespacesAndNewlines)
                                        if !trimmed.isEmpty {
                                            _ = state.renameActor(actor, to: trimmed)
                                        }
                                        inlineRenamingActorID = nil
                                    }
                                    .onKeyPress(.escape) {
                                        inlineRenamingActorID = nil
                                        return .handled
                                    }
                                Button {
                                    let trimmed = inlineRenameDraft.trimmingCharacters(in: .whitespacesAndNewlines)
                                    if !trimmed.isEmpty {
                                        _ = state.renameActor(actor, to: trimmed)
                                    }
                                    inlineRenamingActorID = nil
                                } label: {
                                    Image(systemName: "checkmark")
                                        .font(.system(size: 9.5, weight: .bold))
                                        .foregroundStyle(P.landed)
                                }
                                .buttonStyle(.plain)
                            } else {
                                Text(displayName)
                                    .font(.system(size: 12.5, weight: .semibold))
                                    .foregroundStyle(P.ink)
                                    .lineLimit(1)
                                    .layoutPriority(2)
                                if !shotStatic {
                                    Button {
                                        inlineRenameDraft = displayName
                                        inlineRenamingActorID = actor.id
                                    } label: {
                                        Image(systemName: "pencil")
                                            .font(.system(size: 9, weight: .medium))
                                            .foregroundStyle(P.ink3.opacity(0.75))
                                    }
                                    .buttonStyle(.plain)
                                    .xdiveTooltip("Rename \(displayName)")
                                    .accessibilityLabel("Rename \(displayName)")
                                }
                            }
                            if let sessionTitle {
                                Text("· \(sessionTitle)")
                                    .font(.system(size: 11.5, weight: .regular))
                                    .foregroundStyle(P.ink2)
                                    .lineLimit(1)
                                    .truncationMode(.tail)
                                    .layoutPriority(1)
                            }
                            if !roleTag.isEmpty {
                                Text(roleTag)
                                    .font(.system(size: 9.5, weight: .semibold))
                                    .foregroundStyle(P.canopy)
                                    .padding(.horizontal, 4.5)
                                    .padding(.vertical, 0.5)
                                    .background(Capsule().fill(P.canopy.opacity(colorScheme == .dark ? 0.22 : 0.14)))
                                    .lineLimit(1)
                                    .layoutPriority(1)
                            }
                        }

                        Text(lineTwoStatus)
                            .font(.system(size: 10.5, weight: .regular))
                            .foregroundStyle(turnOnlyDisabled ? P.ink3 : (isTargeted ? P.canopy : P.ink2))
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .allowsHitTesting(!turnOnlyDisabled)
            .accessibilityElement(children: .combine)
            .accessibilityLabel("\(displayName)\(sessionTitle.map { ", \($0)" } ?? "")\(roleTag.isEmpty ? "" : ", \(roleTag)"), \(lineTwoStatus)")
            .accessibilityAddTraits(!turnOnlyDisabled && isTargeted ? .isSelected : [])

            HStack(spacing: 3) {
                Button {
                    openPrimaryHarness(for: actor)
                } label: {
                    Image(systemName: "bubble.left")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(hoverPopoverGroup.activeID == openInID || isTargeted ? P.canopy : P.ink2)
                        .frame(width: 24, height: 24)
                        .glassControlFace(elevated: hoverPopoverGroup.activeID == openInID || isTargeted, cornerRadius: Theme.Radius.chip)
                }
                .buttonStyle(TactilePressStyle(isIcon: true))
                .onHover { hovering in
                    if hovering && !shotStatic {
                        loadInstalledHarnesses(for: actor)
                    }
                }
                .screenLookHoverPopover(id: openInID, group: hoverPopoverGroup, arrowEdge: .top, enabled: !shotStatic, handlesTap: false) {
                    AgentOpenInPopover(
                        actorName: actor.name,
                        harnesses: harnesses(for: actor),
                        loading: loadingHarnessesActorIDs.contains(actor.id) && harnesses(for: actor).isEmpty,
                        staticRender: shotStatic,
                        showArrow: false,
                        onToggleFavorite: { harnessID in
                            toggleFavoriteHarness(harnessID, for: actor)
                        },
                        onReorder: { orderedIDs in
                            reorderHarnesses(orderedIDs, for: actor)
                        },
                        onChatHere: {
                            focusChatHere(for: actor)
                        },
                        onSelect: { item in
                            hoverPopoverGroup.dismiss(id: openInID)
                            openActor(actor, in: item)
                        }
                    )
                }
                .accessibilityLabel("Open \(displayName) in harness or chat here")

                Button {
                    openSurfaceViewer([actor])
                } label: {
                    Image(systemName: "square.grid.2x2")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(P.ink2)
                        .frame(width: 24, height: 24)
                        .glassControlFace(elevated: false, cornerRadius: Theme.Radius.chip)
                }
                .buttonStyle(TactilePressStyle(isIcon: true))
                .accessibilityLabel("View \(displayName) surface")
                .xdiveTooltip("View live surface")
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .opacity(turnOnlyDisabled ? 0.42 : 1.0)
        .background(!turnOnlyDisabled && isTargeted ? P.canopy.opacity(colorScheme == .dark ? 0.14 : 0.09) : Color.clear)
        .contextMenu {
            if !turnOnlyDisabled {
                Button {
                    togglePeerTarget(actor, additive: true)
                } label: {
                    Label(isTargeted ? "Remove from targets" : "Add to targets", systemImage: isTargeted ? "minus.circle" : "plus.circle")
                }
            }
            Button {
                quickDropText = ""
                dropTargetActor = actor
            } label: {
                Label("Drop note…", systemImage: "tray.and.arrow.down")
            }
            Button {
                openSurfaceViewer([actor])
            } label: {
                Label("View live surface", systemImage: "rectangle.inset.filled.on.rectangle")
            }
            Button {
                loadInstalledHarnesses(for: actor)
                hoverPopoverGroup.setClickPinned(true, id: openInID)
            } label: {
                Label("Open in…", systemImage: "arrow.up.forward.app")
            }
            Button {
                state.toggleMute(for: actor)
            } label: {
                Label("Toggle mute", systemImage: "speaker.slash")
            }
            Divider()
            Button {
                state.promptSetPeerRole(for: actor)
            } label: {
                Label("Set role…", systemImage: "tag")
            }
            if !roleTag.isEmpty {
                Button {
                    Task { @MainActor in
                        await state.setPeerRole(peerID: actor.id, role: nil)
                    }
                } label: {
                    Label("Clear role", systemImage: "tag.slash")
                }
            }
            Button {
                state.promptRenameActor(actor)
            } label: {
                Label("Rename…", systemImage: "pencil")
            }
            Button(role: .destructive) {
                removePeer(for: actor)
            } label: {
                Label("Remove from room", systemImage: "person.badge.minus")
            }
        }
    }

    /// Peer-attributed inline approval card (`"<Peer> asks: <title>"`).
    private func peerDecisionCard(_ decision: PeerDecisionItem) -> some View {
        let asker = decision.peerName(matching: liveAgents.visible)
        let decisionRadius = PopoverRoomMetrics.decisionButtonRadius
        return VStack(alignment: .leading, spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                Text("\(asker) asks: \(decision.title)")
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(P.ink)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
                if let summary = decision.distinctSummary {
                    Text(summary)
                        .font(.system(size: 11.5, weight: .regular))
                        .foregroundStyle(P.ink2)
                        .lineLimit(1)
                }
            }

            HStack(spacing: 6) {
                ForEach(Array(decision.quickActions.enumerated()), id: \.element.id) { index, choice in
                    let isPrimary = index == 0 || choice.isPrimaryAction
                    Button {
                        Task { @MainActor in
                            await state.respondToDecision(id: decision.id, choice: choice.id)
                        }
                    } label: {
                        Text(choice.label)
                            .font(.system(size: 11.5, weight: isPrimary ? .semibold : .medium))
                            .foregroundStyle(isPrimary ? P.buttonPrimaryText : P.ink)
                            .lineLimit(1)
                            .truncationMode(.tail)
                            .padding(.horizontal, 10)
                            .frame(maxWidth: isPrimary ? .infinity : nil)
                            .frame(height: 28)
                            .background {
                                TactileButtonFace(primary: isPrimary, pressed: false, cornerRadius: decisionRadius)
                            }
                            .contentShape(RoundedRectangle(cornerRadius: decisionRadius, style: .continuous))
                    }
                    .buttonStyle(TactilePressStyle())
                    .accessibilityLabel("\(choice.label): \(decision.title)")
                }

                if let proofURL = decision.proofURL {
                    Button {
                        NSWorkspace.shared.open(proofURL)
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "arrow.up.right.square")
                                .font(.system(size: 10.5, weight: .semibold))
                            Text("Proof")
                                .font(.system(size: 11.5, weight: .medium))
                                .lineLimit(1)
                        }
                        .foregroundStyle(P.ink)
                        .padding(.horizontal, 9)
                        .frame(height: 28)
                        .glassControlFace(elevated: true, cornerRadius: decisionRadius)
                    }
                    .buttonStyle(TactilePressStyle())
                    .accessibilityLabel("Open proof for \(decision.title)")
                    .xdiveTooltip("Open proof", visibleTriggerLabel: "Proof")
                }
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .glassControlFace(elevated: true, cornerRadius: PopoverRoomMetrics.cardRadius)
        .animation(Theme.Motion.snappy, value: state.pendingDecisions)
    }

    /// Resolves the exact target peer IDs for an outgoing composer message directly via peers.
    static func resolveOutgoingTargetIDs(
        text: String,
        targetedActorIDs: [String],
        visibleActors: [ActorSeen]
    ) -> [String] {
        let mentionedIDs = TeammatesSelection.resolveMentionedActorIDs(in: text, actors: visibleActors)
        if !mentionedIDs.isEmpty {
            return mentionedIDs
        }
        if !targetedActorIDs.isEmpty {
            return targetedActorIDs
        }
        return []
    }

    /// Direct equal-peer routing:
    /// 1. `@mentioned` peers if present
    /// 2. else `targetedActorIDs` if non-empty
    /// 3. else broadcast `actor_steer` (`targeted_actor_ids: []`) to all live peers.
    /// Fails immediately if a targeted peer disconnected.
    func sendInlineChatMessage(_ raw: String? = nil) {
        let text = (raw ?? inlineChatDraft).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        if raw == nil {
            inlineChatDraft = ""
            mentionPickerForcedOpen = false
            mentionPickerSuppressed = false
            mentionHighlightedIndex = 0
        }
        let visible = liveAgents.visible
        let targetIDs = Self.resolveOutgoingTargetIDs(
            text: text,
            targetedActorIDs: targetedActorIDs,
            visibleActors: visible
        )
        if !targetIDs.isEmpty {
            let visibleByID = Set(visible.map(\.id))
            if let missingID = targetIDs.first(where: { !visibleByID.contains($0) }) {
                state.peerDispatchError = "\(missingID) disconnected."
                return
            }
        }
        state.peerDispatchError = nil
        state.setPeerDispatchReceipt(nil)
        let eventID = "room:steer:\(Int(Date().timeIntervalSince1970 * 1000)):\(UUID().uuidString.prefix(6))"
        state.recordRoomMessage(id: eventID, role: "user", text: text, partial: false, modality: "typed")
        Task { @MainActor in
            let res = await state.steerPeersWithReceipt(targetIDs: targetIDs, text: text)
            if !res.ok {
                if targetIDs.count == 1,
                   let sole = visible.first(where: { $0.id == targetIDs[0] }) {
                    state.peerDispatchError = "\(ActiveActors.shortName(for: sole.name)) disconnected."
                } else {
                    state.peerDispatchError = res.error ?? "Could not deliver message to peers."
                }
            } else if res.targets.isEmpty || !res.delivered {
                state.peerDispatchError = "No voice peer in room · click + to add a streaming peer"
            } else {
                let labelsByID = Dictionary(
                    uniqueKeysWithValues: visible.map { ($0.id, ActiveActors.shortName(for: $0.name)) }
                )
                let receipt = res.deliveryReceipt(requestedTargetIDs: targetIDs, labelsByID: labelsByID)
                if receipt.allSucceeded && receipt.deliveredLabels.count > 3 {
                    state.setPeerDispatchReceipt("Sent to \(receipt.deliveredLabels.count) peers")
                } else {
                    state.setPeerDispatchReceipt(receipt.honestSummary(missingActionHint: "offline"))
                }
            }
        }
    }

    /// All live equal peers formatted as `@mention` candidates (zero forced boss entry).
    var mentionCandidates: [InlineMentionOption] {
        let visible = liveAgents.visible
        let avatarMap = Self.distinctAvatarKeys(for: visible)
        var options: [InlineMentionOption] = []
        var seenNames = Set<String>()

        for actor in visible {
            let short = ActiveActors.shortName(for: actor.name).trimmingCharacters(in: .whitespacesAndNewlines)
            let displayName = short.isEmpty ? actor.name : short
            let key = displayName.lowercased()
            guard !displayName.isEmpty, !seenNames.contains(key) else { continue }
            seenNames.insert(key)
            let work = actor.working_on?.trimmingCharacters(in: .whitespacesAndNewlines)
            let subtitle: String? = {
                if let work, !work.isEmpty { return work }
                return ActiveActors.isOnCall(actor) ? "Listening" : Self.peerSubtitle(for: actor)
            }()
            options.append(
                InlineMentionOption(
                    id: "mention:\(actor.id)",
                    name: displayName,
                    avatarKey: avatarMap[actor.id] ?? Self.avatarIdentityKey(for: actor),
                    provider: ActiveActors.provider(for: actor, fallback: nil),
                    status: ActiveActors.status(for: actor),
                    subtitle: subtitle
                )
            )
        }
        return options
    }

    private var activeMentionQuery: InlineMentionParser.ActiveQuery? {
        InlineMentionParser.activeQuery(in: inlineChatDraft)
    }

    private var filteredMentionOptions: [InlineMentionOption] {
        let query = activeMentionQuery?.query ?? ""
        return InlineMentionParser.filter(mentionCandidates, query: query)
    }

    private var isMentionPickerVisible: Bool {
        guard !mentionPickerSuppressed else { return false }
        let triggered = mentionPickerForcedOpen || activeMentionQuery != nil
        return triggered && !filteredMentionOptions.isEmpty
    }

    private func dismissMentionPicker() {
        mentionPickerForcedOpen = false
        mentionPickerSuppressed = activeMentionQuery != nil
        mentionHighlightedIndex = 0
        mentionHoveredIndex = nil
    }

    private func toggleMentionPickerButton() {
        if isMentionPickerVisible {
            dismissMentionPicker()
            if inlineChatDraft.hasSuffix(" @") {
                inlineChatDraft.removeLast(2)
            } else if inlineChatDraft == "@" {
                inlineChatDraft = ""
            }
            return
        }
        mentionPickerSuppressed = false
        mentionPickerForcedOpen = true
        mentionHighlightedIndex = 0
        inlineChatDraft = InlineMentionParser.insertTrigger(into: inlineChatDraft)
        inlineComposerFocused = true
    }

    private func selectMentionOption(_ option: InlineMentionOption) {
        inlineChatDraft = InlineMentionParser.insert(option, into: inlineChatDraft)
        mentionPickerForcedOpen = false
        mentionPickerSuppressed = false
        mentionHighlightedIndex = 0
        mentionHoveredIndex = nil
        inlineComposerFocused = true
    }

    @ViewBuilder
    private var peerComposerSection: some View {
        let mode = state.voiceCaptureMode
        let speaker = speakingActor
        let waveActive = (mode != .idle) || state.listening || isLiveOn || speaker != nil
        let canSend = !inlineChatDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let placeholder = composerPlaceholder

        VStack(alignment: .leading, spacing: 6) {
            if let dispatchError = state.peerDispatchError, !dispatchError.isEmpty {
                HStack(spacing: 5) {
                    Image(systemName: "exclamationmark.circle.fill")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(P.cutaway)
                        .accessibilityHidden(true)
                    Text(dispatchError)
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(P.cutaway)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(
                    RoundedRectangle(cornerRadius: PopoverRoomMetrics.composerTrayRadius, style: .continuous)
                        .fill(P.cutaway.opacity(colorScheme == .dark ? 0.14 : 0.08))
                )
            }

            if isMentionPickerVisible {
                inlineMentionPickerDropdown(options: filteredMentionOptions)
                    .transition(.opacity)
            }

            peerComposerTray(
                placeholder: placeholder,
                mode: mode,
                waveActive: waveActive,
                canSend: canSend
            )
            .zIndex(2)
        }
        .onChange(of: inlineChatDraft) { _, newValue in
            mentionPickerSuppressed = false
            mentionHighlightedIndex = 0
            if InlineMentionParser.activeQuery(in: newValue) == nil {
                mentionPickerForcedOpen = false
            }
        }
        .animation(Theme.Motion.snappy, value: isMentionPickerVisible)
    }

    @ViewBuilder
    private func inlineMentionPickerDropdown(options: [InlineMentionOption]) -> some View {
        let clampedHighlight = min(max(0, mentionHighlightedIndex), max(0, options.count - 1))
        let outerRadius = PopoverRoomMetrics.mentionOuterRadius
        let inset = PopoverRoomMetrics.mentionInset
        let innerRadius = PopoverRoomMetrics.mentionRowRadius

        VStack(alignment: .leading, spacing: 2) {
            HStack {
                Text("Mention")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(P.ink3)
                Spacer(minLength: 6)
                Text("↑↓ · ↵")
                    .font(.system(size: 9.5, weight: .medium).monospacedDigit())
                    .foregroundStyle(P.ink3)
            }
            .padding(.horizontal, 6)
            .padding(.top, 2)
            .padding(.bottom, 2)

            ForEach(Array(options.prefix(6).enumerated()), id: \.element.id) { index, option in
                let isHighlighted = index == clampedHighlight || mentionHoveredIndex == index
                Button {
                    selectMentionOption(option)
                } label: {
                    HStack(spacing: 8) {
                        ActorIdentityStack(
                            actorId: option.avatarKey,
                            size: 20,
                            status: option.status,
                            speechLevel: 0,
                            provider: option.provider
                        )

                        VStack(alignment: .leading, spacing: 1) {
                            Text(option.name)
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(P.ink)
                                .lineLimit(1)
                            if let subtitle = option.subtitle, !subtitle.isEmpty {
                                Text(subtitle)
                                    .font(.system(size: 10.5, weight: .regular))
                                    .foregroundStyle(P.ink3)
                                    .lineLimit(1)
                                    .truncationMode(.tail)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)

                        if index == clampedHighlight {
                            Text("↵")
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(P.ink3)
                                .padding(.horizontal, 4)
                        }
                    }
                    .padding(.horizontal, 7)
                    .padding(.vertical, 5)
                    .background(
                        RoundedRectangle(cornerRadius: innerRadius, style: .continuous)
                            .fill(isHighlighted ? P.glassHover : Color.clear)
                    )
                    .contentShape(RoundedRectangle(cornerRadius: innerRadius, style: .continuous))
                }
                .buttonStyle(.plain)
                .onHover { hovering in
                    if hovering {
                        mentionHoveredIndex = index
                        mentionHighlightedIndex = index
                    } else if mentionHoveredIndex == index {
                        mentionHoveredIndex = nil
                    }
                }
                .accessibilityLabel("Mention \(option.name)")
            }
        }
        .padding(inset)
        .background(
            RoundedRectangle(cornerRadius: outerRadius, style: .continuous)
                .fill(P.popoverGlassBacking)
        )
        .shadow(color: Color.black.opacity(colorScheme == .dark ? 0.34 : 0.12), radius: 12, x: 0, y: 4)
    }

    @ViewBuilder
    private func peerComposerTray(
        placeholder: String,
        mode: VoiceCaptureMode,
        waveActive: Bool,
        canSend: Bool
    ) -> some View {
        let trayRadius = PopoverRoomMetrics.composerTrayRadius
        let railInset = PopoverRoomMetrics.composerRailInset
        let buttonRadius = PopoverRoomMetrics.composerButtonRadius
        let buttonSize: CGFloat = 28

        if mode == .liveDuplex {
            // Continuous live mode: velvety unclipped 40pt signal ribbon (zero clipping dark box!).
            PopoverLiveWaveView(
                meter: state.overlay.model.audioMeter,
                active: waveActive,
                shortcutWords: state.companion.talk.words,
                reduceMotion: reduceMotion,
                shotStatic: shotStatic,
                height: 40
            ) {
                state.setLive(false)
            }
            .frame(maxWidth: .infinity)
        } else {
            VStack(alignment: .leading, spacing: 4) {
                // Top text input row: crisp 13.5pt type, dynamic placeholder ("Message everyone…" / "Message <Name>…")
                Group {
                    if shotStatic {
                        Text(inlineChatDraft.isEmpty ? placeholder : inlineChatDraft)
                            .font(.system(size: 13.5, weight: .regular))
                            .foregroundStyle(inlineChatDraft.isEmpty ? P.ink3 : P.ink)
                            .lineLimit(2)
                            .frame(maxWidth: .infinity, minHeight: 20, alignment: .leading)
                    } else {
                        TextField(placeholder, text: $inlineChatDraft, axis: .vertical)
                            .textFieldStyle(.plain)
                            .font(.system(size: 13.5, weight: .regular))
                            .foregroundStyle(P.ink)
                            .lineLimit(1...4)
                            .focused($inlineComposerFocused)
                            .onSubmit {
                                if isMentionPickerVisible {
                                    let opts = filteredMentionOptions
                                    let idx = min(max(0, mentionHighlightedIndex), max(0, opts.count - 1))
                                    if idx < opts.count {
                                        selectMentionOption(opts[idx])
                                    }
                                } else {
                                    sendInlineChatMessage()
                                }
                            }
                            .onKeyPress(.downArrow) {
                                guard isMentionPickerVisible else { return .ignored }
                                let count = min(filteredMentionOptions.count, 6)
                                guard count > 0 else { return .ignored }
                                mentionHighlightedIndex = (mentionHighlightedIndex + 1) % count
                                return .handled
                            }
                            .onKeyPress(.upArrow) {
                                guard isMentionPickerVisible else { return .ignored }
                                let count = min(filteredMentionOptions.count, 6)
                                guard count > 0 else { return .ignored }
                                mentionHighlightedIndex = (mentionHighlightedIndex - 1 + count) % count
                                return .handled
                            }
                            .onKeyPress(.escape) {
                                guard isMentionPickerVisible else { return .ignored }
                                dismissMentionPicker()
                                return .handled
                            }
                            .onKeyPress(keys: [.return]) { press in
                                if press.modifiers.contains(.shift) {
                                    return .ignored
                                }
                                if isMentionPickerVisible {
                                    let opts = filteredMentionOptions
                                    let idx = min(max(0, mentionHighlightedIndex), max(0, opts.count - 1))
                                    if idx < opts.count {
                                        selectMentionOption(opts[idx])
                                        return .handled
                                    }
                                }
                                sendInlineChatMessage()
                                return .handled
                            }
                            .accessibilityLabel(placeholder)
                    }
                }
                .padding(.horizontal, 12)
                .padding(.top, 10)
                .padding(.bottom, 4)

                // Bottom action row INSIDE the borderless tonal Liquid Glass composer container
                HStack(spacing: 6) {
                    if mode == .turnDictate {
                        // Lossless single-turn dictation: [ ✕ ] Cancel + fixed 28pt wave + [ ✓ ] Done + [ ↑ ] Send
                        Button {
                            state.cancelTurnDictation()
                        } label: {
                            Image(systemName: "xmark")
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(composerCancelHovered ? P.ink : P.ink2)
                                .frame(width: buttonSize, height: buttonSize)
                                .glassControlFace(elevated: true, hovered: composerCancelHovered, cornerRadius: buttonRadius)
                        }
                        .buttonStyle(TactilePressStyle(isIcon: true))
                        .onHover { composerCancelHovered = $0 }
                        .accessibilityLabel("Cancel dictation")
                        .xdiveTooltip("Cancel dictation without sending")

                        PopoverLiveWaveView(
                            meter: state.overlay.model.audioMeter,
                            active: true,
                            shortcutWords: state.companion.talk.words,
                            reduceMotion: reduceMotion,
                            shotStatic: shotStatic,
                            height: buttonSize
                        ) {
                            state.finishTurnDictation(autoSend: false)
                        }
                        .frame(maxWidth: .infinity)

                        Button {
                            state.finishTurnDictation(autoSend: false)
                        } label: {
                            Image(systemName: "checkmark")
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(composerDoneHovered ? P.ink : P.ink2)
                                .frame(width: buttonSize, height: buttonSize)
                                .glassControlFace(elevated: true, hovered: composerDoneHovered, cornerRadius: buttonRadius)
                        }
                        .buttonStyle(TactilePressStyle(isIcon: true))
                        .onHover { composerDoneHovered = $0 }
                        .accessibilityLabel("Finish dictating into draft")
                        .xdiveTooltip("Done dictating (edit before sending)")

                        Button {
                            state.finishTurnDictation(autoSend: true)
                        } label: {
                            Image(systemName: "arrow.up")
                                .font(.system(size: 11, weight: .bold))
                                .foregroundStyle(P.buttonPrimaryText)
                                .frame(width: buttonSize, height: buttonSize)
                                .background {
                                    TactileButtonFace(primary: true, pressed: false, cornerRadius: buttonRadius)
                                }
                                .contentShape(RoundedRectangle(cornerRadius: buttonRadius, style: .continuous))
                        }
                        .buttonStyle(TactilePressStyle(isIcon: true))
                        .accessibilityLabel("Finish dictating and send")
                        .xdiveTooltip("Finish dictating and send")
                    } else {
                        // Idle composer: [ @ ] Mention — Spacer — [ 🎙 ] Dictate + [ ↑ ] Send
                        Button {
                            toggleMentionPickerButton()
                        } label: {
                            Image(systemName: "at")
                                .font(.system(size: 11.5, weight: .semibold))
                                .foregroundStyle(isMentionPickerVisible ? P.canopy : (composerMentionHovered ? P.ink : P.ink2))
                                .frame(width: buttonSize, height: buttonSize)
                                .glassControlFace(elevated: true, hovered: composerMentionHovered, cornerRadius: buttonRadius)
                        }
                        .buttonStyle(TactilePressStyle(isIcon: true))
                        .onHover { composerMentionHovered = $0 }
                        .accessibilityLabel("Mention a peer")
                        .xdiveTooltip("Mention a peer (@)")

                        Spacer(minLength: 6)

                        Button {
                            state.startTurnDictation()
                        } label: {
                            Image(systemName: "mic.fill")
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(composerMicHovered ? P.ink : P.ink2)
                                .frame(width: buttonSize, height: buttonSize)
                                .glassControlFace(elevated: true, hovered: composerMicHovered, cornerRadius: buttonRadius)
                        }
                        .buttonStyle(TactilePressStyle(isIcon: true))
                        .onHover { composerMicHovered = $0 }
                        .accessibilityLabel("Dictate message")
                        .xdiveTooltip("Dictate a single message (won't send until Done or Send)")

                        Button {
                            sendInlineChatMessage()
                        } label: {
                            Image(systemName: "arrow.up")
                                .font(.system(size: 11, weight: .bold))
                                .foregroundStyle(canSend ? P.buttonPrimaryText : P.ink3)
                                .frame(width: buttonSize, height: buttonSize)
                                .background {
                                    if canSend {
                                        TactileButtonFace(primary: true, pressed: false, cornerRadius: buttonRadius)
                                    } else {
                                        BorderlessTonalGlassWell(cornerRadius: buttonRadius, lifted: true)
                                    }
                                }
                                .contentShape(RoundedRectangle(cornerRadius: buttonRadius, style: .continuous))
                        }
                        .buttonStyle(TactilePressStyle(isIcon: true))
                        .disabled(!canSend)
                        .accessibilityLabel("Send message")
                    }
                }
                .padding(.horizontal, railInset)
                .padding(.bottom, railInset)
                .padding(.top, 2)
            }
            .background(
                BorderlessTonalGlassWell(cornerRadius: trayRadius, focused: inlineComposerFocused)
            )
        }
    }

    // MARK: - Living Signal Ribbon (velvety Siri-silk wave with generous vertical breathing room)

    private var speakingActor: ActorSeen? {
        liveAgents.visible.first(where: { $0.speaking })
    }

    var askField: some View {
        let isActiveMic = state.listening || isLiveOn
        let speaker = speakingActor
        let active = isActiveMic || speaker != nil
        let shortcutWords = state.companion.talk.words
        return PopoverLiveWaveView(
            meter: state.overlay.model.audioMeter,
            active: active,
            shortcutWords: shortcutWords,
            reduceMotion: reduceMotion,
            shotStatic: shotStatic
        ) {
            if isLiveOn || state.listening {
                state.stopDeskVoice()
            } else {
                state.startDeskHandsFreeVoice()
            }
        }
    }

    // MARK: - Conditional Notices

    func brainProblem(_ note: String) -> some View {
        let failed: Bool = { if case .unreachable = state.status { return true }; return false }()
        return HStack(alignment: .center, spacing: 8) {
            if failed {
                Image(systemName: "exclamationmark.triangle.fill").font(.system(size: 11)).foregroundStyle(P.cutaway)
            } else {
                ProgressView().controlSize(.mini)
            }
            Text(note).font(T.caption).foregroundStyle(P.ink2).lineLimit(2)
                .textSelection(.enabled)
            Spacer(minLength: 0)
            if failed { Button("Retry") { state.connect() }.buttonStyle(LinkButton(color: P.canopy)) }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous).fill(P.glassWell))
        .overlay(RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous).stroke(P.glassBorder, lineWidth: 0.5))
        .accessibilityElement(children: .combine)
    }

    func modelOffer(_ offer: ModelChoice.Offer) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill").font(.system(size: 11)).foregroundStyle(P.hold)
                Text(offer.note).font(T.callout).foregroundStyle(P.ink).fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
            }
            .accessibilityElement(children: .combine)
            HStack(spacing: 8) {
                Button(offer.title) { if !state.acceptModelOffer() { openSettings() } }.buttonStyle(PrimaryButton())
                if offer.provider != nil {
                    Button("Other models") { openSettings() }.buttonStyle(LinkButton())
                }
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous).fill(P.glassWell))
        .overlay(RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous).stroke(P.hold.opacity(0.55), lineWidth: 0.75))
        .onAppear { if state.chatgptSignIn == .unchecked { state.checkChatGPTPlan() } }
    }

    func shortcutNotice(_ note: String, dismissable: Bool) -> some View {
        HStack(alignment: .center, spacing: 6) {
            Image(systemName: "keyboard").font(.system(size: 10.5)).foregroundStyle(P.hold)
            Text(note).font(T.caption).foregroundStyle(P.ink2).lineLimit(2)
            Spacer(minLength: 0)
            if dismissable {
                Button("OK") { state.talkMovedNote = nil }.buttonStyle(LinkButton(color: P.ink))
            } else {
                Button("Change") { openSettings() }.buttonStyle(LinkButton(color: P.ink))
            }
        }
    }

    func updateNotice(_ note: String) -> some View {
        HStack(alignment: .center, spacing: 6) {
            Image(systemName: "arrow.down.circle").font(.system(size: 10.5)).foregroundStyle(P.sky)
            Text(note).font(T.caption).foregroundStyle(P.ink2).lineLimit(1)
            Spacer(minLength: 0)
            Button("Download…") { state.openUpdate() }.buttonStyle(LinkButton(color: P.ink))
            Button("Later") { state.updateNote = nil }.buttonStyle(LinkButton())
        }
        .accessibilityElement(children: .contain)
    }

    // MARK: - Active Task & Problem Banner (zero spoken-reply Copy/Insert dictation relic)

    private func permissionPrompt(for text: String) -> (label: String, settingsURL: String)? {
        let lower = text.lowercased()
        if lower.contains("screen recording") {
            return ("Screen Recording off", "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")
        }
        if lower.contains("accessibility") || lower.contains("protection override") {
            return ("Accessibility off", "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")
        }
        if lower.contains("microphone is off") || lower.contains("microphone is blocked") {
            return ("Microphone off", "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone")
        }
        if lower.contains("camera access") || lower.contains("camera is off") || lower.contains("camera is blocked") {
            return ("Camera off", "x-apple.systempreferences:com.apple.preference.security?Privacy_Camera")
        }
        return nil
    }

    func problemCard(_ text: String) -> some View {
        Group {
            if let perm = permissionPrompt(for: text) {
                HStack(spacing: 8) {
                    Image(systemName: "lock.shield")
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(P.cutaway)
                    Text(perm.label)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(P.ink)
                        .lineLimit(1)
                    Spacer(minLength: 6)
                    Button {
                        if let url = URL(string: perm.settingsURL) {
                            NSWorkspace.shared.open(url)
                        }
                    } label: {
                        Text("Open Settings")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(P.ink)
                            .padding(.horizontal, 8)
                            .frame(height: 22)
                            .background(
                                RoundedRectangle(cornerRadius: Theme.Radius.chip, style: .continuous)
                                    .fill(P.glassWell)
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: Theme.Radius.chip, style: .continuous)
                                    .strokeBorder(P.glassBorder, lineWidth: 0.5)
                            )
                    }
                    .buttonStyle(.plain)
                    AnswerDismissButton {
                        state.answer = nil
                    }
                }
                .padding(.horizontal, 11)
                .padding(.vertical, 8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous).fill(P.glassWell))
                .overlay(
                    RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous)
                        .strokeBorder(P.glassBorder, lineWidth: 0.5)
                )
            } else {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(alignment: .top, spacing: 8) {
                        Image(systemName: "exclamationmark.circle.fill")
                            .font(.system(size: 12.5))
                            .foregroundStyle(P.cutaway)
                            .padding(.top, 2)
                        Text(text)
                            .font(.system(size: 12.5, weight: .regular))
                            .lineSpacing(3)
                            .foregroundStyle(P.ink.opacity(0.90))
                            .multilineTextAlignment(.leading)
                            .lineLimit(3)
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        AnswerDismissButton {
                            state.answer = nil
                        }
                    }
                }
                .padding(11)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous).fill(P.glassWell))
                .overlay(
                    RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous)
                        .strokeBorder(P.cutaway.opacity(0.35), lineWidth: 0.5)
                )
            }
        }
    }

    /// Deterministic per-seat avatar seed: prefers the actor's unique seat/client `id`
    /// so two seats with similar or bare provider names never collapse onto the same face.
    static func avatarIdentityKey(for actor: ActorSeen) -> String {
        let trimmedID = actor.id.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedID.isEmpty { return trimmedID }
        let short = ActiveActors.shortName(for: actor.name).trimmingCharacters(in: .whitespacesAndNewlines)
        return short.isEmpty ? "xdive" : short
    }

    /// Deterministically maps each visible actor in the popover to a visually distinct avatar key
    /// across VRM (palette), Characters (backdrop + topper), and Globs (silhouette) so no two
    /// visible seats in the popover ever collapse onto the same face.
    static func distinctAvatarKeys(for actors: [ActorSeen]) -> [String: String] {
        var result: [String: String] = [:]
        var usedVrmPalettes = Set<Int>()
        var usedCharacterSignatures = Set<String>()
        var usedGlobKinds = Set<GlobCharacterKind>()
        var lastVrmPalette: Int?
        var lastCharacterBackdrop: LivingCharacterTraits.Backdrop?

        for actor in actors {
            let base = avatarIdentityKey(for: actor)
            var chosen = base
            var chosenVrm = VrmActorTraits.forActor(base)
            var chosenChar = LivingCharacterTraits.forActor(base)
            var chosenGlob = GlobCharacterTraits.forActor(base)

            func collides(vrm: VrmActorTraits, char: LivingCharacterTraits, glob: GlobCharacterTraits) -> Bool {
                if usedVrmPalettes.count < VrmActorTraits.studioPalettes.count, usedVrmPalettes.contains(vrm.paletteIndex) {
                    return true
                }
                if lastVrmPalette == vrm.paletteIndex {
                    return true
                }
                let charSig = "\(char.backdrop.rawValue):\(char.topper.rawValue)"
                if usedCharacterSignatures.contains(charSig) || lastCharacterBackdrop == char.backdrop {
                    return true
                }
                if usedGlobKinds.count < GlobCharacterKind.allCases.count, usedGlobKinds.contains(glob.kind) {
                    return true
                }
                return false
            }

            if collides(vrm: chosenVrm, char: chosenChar, glob: chosenGlob) {
                for salt in 1...48 {
                    let candidate = "\(base)#v\(salt)"
                    let candVrm = VrmActorTraits.forActor(candidate)
                    let candChar = LivingCharacterTraits.forActor(candidate)
                    let candGlob = GlobCharacterTraits.forActor(candidate)
                    if !collides(vrm: candVrm, char: candChar, glob: candGlob) {
                        chosen = candidate
                        chosenVrm = candVrm
                        chosenChar = candChar
                        chosenGlob = candGlob
                        break
                    }
                }
            }

            result[actor.id] = chosen
            usedVrmPalettes.insert(chosenVrm.paletteIndex)
            usedCharacterSignatures.insert("\(chosenChar.backdrop.rawValue):\(chosenChar.topper.rawValue)")
            usedGlobKinds.insert(chosenGlob.kind)
            lastVrmPalette = chosenVrm.paletteIndex
            lastCharacterBackdrop = chosenChar.backdrop
        }
        return result
    }

    private var activeTaskActor: ActorSeen? {
        liveAgents.visible.first(where: { $0.speaking || !($0.working_on?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true) })
    }

    private var activeTaskActorName: String {
        if let actor = activeTaskActor {
            return ActiveActors.shortName(for: actor.name)
        }
        if let seat = state.agentNames.first, !seat.isEmpty { return ActiveActors.shortName(for: seat) }
        return "xdive"
    }

    private var activeTaskAvatarKey: String {
        if let actor = activeTaskActor {
            let map = Self.distinctAvatarKeys(for: liveAgents.visible)
            return map[actor.id] ?? Self.avatarIdentityKey(for: actor)
        }
        return activeTaskActorName
    }

    func now(_ t: TaskRecord) -> some View {
        let waitingCount = t.steps.filter { $0.status == .waiting }.count
        let needsApproval = waitingCount > 0 || state.overlay.model.confirm != nil
        let pendingSummary = state.pendingApprovalSummary?.trimmingCharacters(in: .whitespacesAndNewlines)

        let primaryHeadline: String = {
            if needsApproval, let summary = pendingSummary, !summary.isEmpty {
                return summary.hasSuffix("?") ? summary : "\(summary)?"
            }
            return t.title
        }()

        let quietSubtitle: String? = {
            if needsApproval, let summary = pendingSummary, !summary.isEmpty {
                let cleanTitle = t.title.trimmingCharacters(in: .whitespacesAndNewlines)
                if !cleanTitle.isEmpty && cleanTitle.caseInsensitiveCompare(summary) != .orderedSame {
                    return cleanTitle
                }
                return nil
            }
            if state.menuBarActivity.displayLabel == .paused { return "Paused" }
            if let activeStep = t.steps.first(where: { $0.status == .active }) {
                let text = activeStep.text.trimmingCharacters(in: .whitespacesAndNewlines)
                if !text.isEmpty && text.caseInsensitiveCompare(t.title) != .orderedSame {
                    return text
                }
            }
            return nil
        }()

        return TimelineView(.periodic(from: .now, by: 0.25)) { ctx in
            let countdownSecs = state.pendingApprovalCountdownSeconds()
            VStack(alignment: .leading, spacing: 0) {
                // Top line: overlapping actor avatar + model logo stack + name on left, calm single timing signal on right.
                HStack(spacing: 8) {
                    ActorIdentityStack(
                        actorId: activeTaskAvatarKey,
                        size: 26,
                        status: needsApproval ? .needsYou : ((activeTaskActor?.speaking ?? false) ? .speaking : .working),
                        speechLevel: 0,
                        provider: activeTaskActor.flatMap { ActiveActors.provider(for: $0, fallback: state.provider) } ?? state.provider
                    )
                    Text(activeTaskActorName)
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(P.ink)
                        .lineLimit(1)

                    Spacer(minLength: 8)

                    if needsApproval {
                        Text("in \(countdownSecs) s")
                            .font(.system(size: 11.5, weight: .semibold).monospacedDigit())
                            .foregroundStyle(P.hold)
                            .fixedSize()
                    } else {
                        Text(elapsed(t.duration))
                            .font(T.mono.monospacedDigit())
                            .foregroundStyle(P.ink3)
                            .fixedSize()
                        Button { state.stop() } label: {
                            Text("Stop")
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(P.ink2)
                                .padding(.horizontal, 9)
                                .frame(height: 22)
                                .glassControlFace(elevated: true, cornerRadius: Theme.Radius.chip)
                        }
                        .buttonStyle(TactilePressStyle())
                        .accessibilityLabel("Stop task")
                        .xdiveTooltip("Stop", shortcut: "Esc ×2", visibleTriggerLabel: "Stop")
                    }
                }

                // Main line: 1 clear human phrase + quiet subtitle + subtle expandable step toggle.
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(primaryHeadline)
                            .font(.system(size: 15, weight: .semibold))
                            .tracking(-0.2)
                            .foregroundStyle(P.ink)
                            .lineLimit(1)
                        if let quietSubtitle {
                            Text(quietSubtitle)
                                .font(.system(size: 12, weight: .regular))
                                .foregroundStyle(P.ink2)
                                .lineLimit(1)
                        }
                    }

                    Spacer(minLength: 6)

                    if !t.steps.isEmpty {
                        Button {
                            withAnimation(.easeOut(duration: 0.18)) {
                                stepsExpanded.toggle()
                            }
                        } label: {
                            HStack(spacing: 4) {
                                Text("\(t.steps.count) \(t.steps.count == 1 ? "step" : "steps")")
                                    .font(.system(size: 11, weight: .medium).monospacedDigit())
                                Image(systemName: "chevron.down")
                                    .font(.system(size: 8.5, weight: .semibold))
                                    .rotationEffect(.degrees(stepsExpanded ? 180 : 0))
                            }
                            .foregroundStyle(stepsHovered ? P.ink : P.ink3)
                            .padding(.horizontal, 7)
                            .frame(height: 22)
                            .background(
                                RoundedRectangle(cornerRadius: Theme.Radius.chip, style: .continuous)
                                    .fill(stepsHovered ? P.glassHover : Color.clear)
                            )
                            .contentShape(RoundedRectangle(cornerRadius: Theme.Radius.chip, style: .continuous))
                        }
                        .buttonStyle(TactilePressStyle())
                        .padding(.trailing, -7)
                        .onHover { stepsHovered = $0 }
                        .accessibilityLabel(stepsExpanded ? "Hide \(t.steps.count) steps" : "Show \(t.steps.count) steps")
                        .accessibilityValue(stepsExpanded ? "Expanded" : "Collapsed")
                        .xdiveTooltip(stepsExpanded ? "Hide step trace" : "Inspect \(t.steps.count) steps")
                    }
                }
                .padding(.top, 12)

                // Spacious, zero-duplication action row: pure "Allow" beside subtle "Stop".
                if needsApproval {
                    HStack(spacing: 8) {
                        Button {
                            state.approvePendingAction(source: .click)
                        } label: {
                            HStack(spacing: 6) {
                                Image(systemName: "checkmark")
                                    .font(.system(size: 11, weight: .bold))
                                Text("Allow")
                                    .font(.system(size: 12.5, weight: .semibold))
                            }
                            .foregroundStyle(P.buttonPrimaryText)
                            .frame(maxWidth: .infinity)
                            .frame(height: 32)
                            .buttonFace(primary: true, pressed: false, cornerRadius: Theme.Radius.button)
                        }
                        .buttonStyle(TactilePressStyle())
                        .accessibilityLabel("Allow")
                        .xdiveTooltip("Approve now (auto-runs in \(countdownSecs) s)", visibleTriggerLabel: "Allow")

                        Button { state.stop() } label: {
                            Text("Stop")
                                .font(.system(size: 12.5, weight: .medium))
                                .foregroundStyle(P.ink2)
                                .padding(.horizontal, 16)
                                .frame(height: 32)
                                .glassControlFace(elevated: true, cornerRadius: Theme.Radius.button)
                        }
                        .buttonStyle(TactilePressStyle())
                        .accessibilityLabel("Stop task")
                        .xdiveTooltip("Stop", shortcut: "Esc ×2", visibleTriggerLabel: "Stop")
                    }
                    .padding(.top, 14)
                }

                // Expandable developer trace: collapsed by default so the card breathes effortlessly.
                if stepsExpanded && !t.steps.isEmpty {
                    VStack(alignment: .leading, spacing: 3) {
                        ForEach(Array(t.steps.enumerated()), id: \.element.id) { index, s in
                            stepRow(s, time: ctx.date.timeIntervalSinceReferenceDate, countdownSecs: countdownSecs, hasNext: index < t.steps.count - 1)
                                .transition(.opacity)
                        }
                    }
                    .padding(.top, 12)
                    .transition(.opacity)
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
            .glassControlFace(elevated: false, cornerRadius: Theme.Radius.card)
            .animation(Theme.Motion.soft, value: t.steps)
        }
    }

    @ViewBuilder
    func stepRow(_ s: Step, time: Double, countdownSecs: Int, hasNext: Bool) -> some View {
        let content = HStack(spacing: 9) {
            StepGlyph(status: s.status, time: time)
                .overlay(alignment: .bottom) {
                    if hasNext {
                        Rectangle()
                            .fill(P.hairlineStrong)
                            .frame(width: 1, height: 6)
                            .offset(y: 9)
                    }
                }
            Text(s.text)
                .font(s.status == .active || s.status == .waiting ? T.label : T.callout)
                .foregroundStyle(s.status == .todo ? P.ink2 : P.ink)
                .lineLimit(1)
            Spacer(minLength: 6)
            if s.status == .waiting {
                Text("Waiting")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(P.hold)
            } else if s.totalMs > 0 {
                Text(String(format: "%.1f s", s.totalMs / 1000))
                    .font(T.mono.monospacedDigit())
                    .foregroundStyle(P.ink3)
            } else if s.status == .todo {
                Text("Queued")
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(P.ink3)
            }
        }
        .frame(height: 25)

        if s.status == .waiting {
            Button {
                state.approvePendingAction(source: .click)
            } label: {
                content
                    .padding(.horizontal, 6)
                    .background(
                        RoundedRectangle(cornerRadius: Theme.Radius.chip, style: .continuous)
                            .fill(P.hold.opacity(0.08))
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: Theme.Radius.chip, style: .continuous)
                            .strokeBorder(P.hold.opacity(0.22), lineWidth: 0.5)
                    )
            }
            .buttonStyle(.plain)
            .padding(.horizontal, -6)
            .accessibilityLabel("Allow \(s.text)")
            .xdiveTooltip("Click to allow \(s.text) now")
        } else {
            content
                .accessibilityElement(children: .combine)
                .accessibilityValue("\(s.status.rawValue), \(String(format: "%.1f", s.totalMs / 1000)) seconds")
        }
    }

    // MARK: - Single Calm Footer Row (teammate chips on left + Live / Talk button on right)

    /// Clean plain human tooltip copy for the `Live` footer toggle (never exposes raw internal engine strings).
    static func liveButtonTooltip(isLiveOn: Bool) -> String {
        isLiveOn ? "Live mode on — click to stop" : "Talk while xdive watches and acts"
    }

    /// Clean plain human tooltip copy for YOUR microphone mute button.
    static func micMuteTooltip(isMicMuted: Bool) -> String {
        isMicMuted ? "Unmute your mic" : "Mute your mic"
    }

    /// Clean plain human tooltip copy for the AI speaker / voice + sound effects mixer button.
    static func speakerMixerTooltip(voiceMuted: Bool, sfxMuted: Bool) -> String {
        if voiceMuted && sfxMuted {
            return "AI voice & sound effects muted — click to adjust"
        }
        return "Adjust AI voice & sound effects"
    }

    var footer: some View {
        VStack(alignment: .leading, spacing: 8) {
            if targetedActors.count >= 2 {
                MultiTargetActorDetailStrip(
                    actors: targetedActors,
                    messageExpanded: $multiMessageExpanded,
                    onSendMessage: { targets, text in await sendMessage(to: targets, text: text) },
                    onViewSurfaces: { targets in openSurfaceViewer(targets) },
                    onTargetAll: clearTargets
                )
            }
        }
        .onChange(of: focusedActorID) { _, newValue in
            messageExpanded = false
            if let id = newValue, let actor = liveAgents.visible.first(where: { $0.id == id }) {
                loadInstalledHarnesses(for: actor)
            }
        }
        .onChange(of: state.actors) { _, _ in
            guard !targetedActorIDs.isEmpty else { return }
            let visibleIDs = Set(liveAgents.visible.map(\.id))
            let pruned = TeammatesSelection.prune(targetedActorIDs, keeping: visibleIDs)
            if pruned != targetedActorIDs {
                targetedActorIDs = pruned
                focusedActorID = (pruned.count == 1) ? pruned.first : nil
                syncTargetedActorsToBrain(pruned)
            }
        }
    }

    func elapsed(_ s: Double) -> String { String(format: "%d:%02d", Int(s) / 60, Int(s) % 60) }
}

/// Isolated leaf view owning the live voice waveform inside the menu bar popover.
/// Subscribes directly to `AudioSignalMeter` so 60/120 Hz voice updates NEVER invalidate
/// `PopoverView` or its horizontal `TeammatesView` scroll strip, and pauses completely
/// during silence (0% CPU, zero fake slow oscillation).
struct PopoverLiveWaveView: View {
    @ObservedObject var meter: AudioSignalMeter
    let active: Bool
    let shortcutWords: String
    let reduceMotion: Bool
    let shotStatic: Bool
    var height: CGFloat = 40
    let onTap: () -> Void

    var body: some View {
        let rawMic = LivingSignalMath.clamp01(meter.level)
        let hasLiveVoice = rawMic > 0.001
        let paused = reduceMotion || shotStatic || !hasLiveVoice

        return Button(action: onTap) {
            TimelineView(.animation(paused: paused)) { ctx in
                let t = reduceMotion ? 0.0 : (shotStatic ? 1.45 : (hasLiveVoice ? ctx.date.timeIntervalSinceReferenceDate : 0.0))
                let bands: [Double] = {
                    if shotStatic && active && rawMic < LivingSignalTokens.silenceThreshold {
                        let fixtureLevel = 0.45
                        return (0..<12).map { i in
                            let spread = 1.0 - abs(Double(i) - 5.5) / 6.5
                            return LivingSignalMath.clamp01(fixtureLevel * (0.65 + 0.35 * spread))
                        }
                    }
                    return hasLiveVoice ? meter.bands : Array(repeating: 0.0, count: AudioSignalMeter.bandCount)
                }()

                CenterWaveView(
                    signal: bands,
                    colors: LivingSignalPalette.screenLookPrism,
                    active: active,
                    compact: height <= 32,
                    time: t,
                    ribbonCount: 14,
                    reduceMotion: reduceMotion,
                    preSmoothed: !shotStatic
                )
                .frame(maxWidth: .infinity)
            }
            .frame(maxWidth: .infinity)
            .frame(height: height)
            .contentShape(Rectangle())
        }
        .buttonStyle(TactilePressStyle())
        .accessibilityLabel(active ? "Stop listening" : "Talk to xdive")
        .xdiveTooltip(active ? "Click to stop listening" : "Click or hold to talk", shortcut: active ? nil : shortcutWords)
    }
}

/// Reactive Invite hover/click popover content observing `LiveSurfaceShareController` directly
/// so the live share URL populates immediately without waiting for an unrelated `AppState` redraw.
private struct InviteHoverPopoverView: View {
    @ObservedObject var surfaceShare: LiveSurfaceShareController
    let roomDisplayName: String
    let controlSocketPort: Int
    @Binding var inviteCopied: Bool
    @Binding var showShareQRPopover: Bool

    var body: some View {
        let liveLink = surfaceShare.shareLink ?? ""
        VStack(alignment: .leading, spacing: 8) {
            Text("Invite anyone to \(roomDisplayName)")
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(P.ink)

            HStack(spacing: 8) {
                if !liveLink.isEmpty {
                    Text(liveLink)
                        .font(.system(size: 10.5, weight: .regular, design: .monospaced))
                        .foregroundStyle(P.ink2)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .frame(maxWidth: .infinity, alignment: .leading)
                } else if surfaceShare.isOffline {
                    Text("Not connected — copy local invite")
                        .font(.system(size: 11, weight: .regular))
                        .foregroundStyle(P.ink3)
                        .frame(maxWidth: .infinity, alignment: .leading)
                } else {
                    Text("Starting room link…")
                        .font(.system(size: 11, weight: .regular))
                        .foregroundStyle(P.ink3)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }

                Button {
                    let textToCopy = liveLink.isEmpty ? GroupCallInvite.line(port: controlSocketPort) : liveLink
                    let pb = NSPasteboard.general
                    pb.clearContents()
                    pb.setString(textToCopy, forType: .string)
                    withAnimation(Theme.Motion.snappy) { inviteCopied = true }
                    Task { @MainActor in
                        try? await Task.sleep(for: .milliseconds(1500))
                        withAnimation(Theme.Motion.snappy) { inviteCopied = false }
                    }
                } label: {
                    Image(systemName: inviteCopied ? "checkmark" : "doc.on.doc")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(inviteCopied ? P.landed : P.ink)
                        .frame(width: 26, height: 24)
                        .background {
                            TactileButtonFace(primary: false, pressed: false, cornerRadius: Theme.Radius.chip)
                        }
                }
                .buttonStyle(TactilePressStyle(isIcon: true))
                .xdiveTooltip("Copy universal room link")

                if !liveLink.isEmpty {
                    Button {
                        showShareQRPopover.toggle()
                    } label: {
                        Image(systemName: "qrcode")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(P.ink)
                            .frame(width: 26, height: 24)
                            .background {
                                TactileButtonFace(primary: false, pressed: false, cornerRadius: Theme.Radius.chip)
                            }
                    }
                    .buttonStyle(TactilePressStyle(isIcon: true))
                    .xdiveTooltip("Show QR code")
                    .popover(isPresented: $showShareQRPopover, arrowEdge: .bottom) {
                        ShareQRCodePopoverContent(link: liveLink)
                    }
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .background(
                BorderlessTonalGlassWell(cornerRadius: PopoverRoomMetrics.decisionButtonRadius, lifted: false)
            )
        }
        .padding(4)
        .frame(width: 288)
    }
}

/// Clean trailing Live / Talk toggle pill in the single calm footer row.
private struct FooterLiveButton: View {
    let icon: String
    let label: String
    let active: Bool
    let tooltip: String
    let action: () -> Void
    @ViewState private var hovered = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 5) {
                Image(systemName: icon)
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(active ? P.canopy : P.ink2)
                Text(label)
                    .font(.system(size: 11.5, weight: active ? .semibold : .medium))
                    .foregroundStyle(active ? P.ink : P.ink2)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
            }
            .padding(.horizontal, 10)
            .frame(height: 28)
            .glassControlFace(elevated: active, hovered: hovered, cornerRadius: Theme.Radius.button)
        }
        .buttonStyle(TactilePressStyle())
        .onHover { hovered = $0 }
        .xdiveTooltip(tooltip, visibleTriggerLabel: label)
        .accessibilityLabel(label)
        .accessibilityAddTraits(active ? .isSelected : [])
    }
}

/// Whisper-quiet top-right dismiss control inside `answerCard`.
private struct AnswerDismissButton: View {
    let action: () -> Void
    @ViewState private var hovered = false

    var body: some View {
        Button(action: action) {
            Image(systemName: "xmark")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(hovered ? P.ink2 : P.ink3)
                .frame(width: 20, height: 20)
                .background(
                    RoundedRectangle(cornerRadius: Theme.Radius.chip, style: .continuous)
                        .fill(hovered ? P.glassHover : Color.clear)
                )
                .contentShape(RoundedRectangle(cornerRadius: Theme.Radius.chip, style: .continuous))
        }
        .buttonStyle(TactilePressStyle())
        .onHover { hovered = $0 }
        .accessibilityLabel("Dismiss")
        .xdiveTooltip("Dismiss")
    }
}

/// Sleek, whisper-quiet borderless micro-action control inside `answerCard`
/// (compact icon + 11.5pt medium label, subtle hover tint only — zero chunky pill boxes).
private struct AnswerMicroActionButton: View {
    let icon: String
    let label: String
    let tooltip: String
    let action: () -> Void
    @ViewState private var hovered = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 4.5) {
                Image(systemName: icon)
                    .font(.system(size: 10.5, weight: .medium))
                Text(label)
                    .font(.system(size: 11.5, weight: .medium))
                    .lineLimit(1)
            }
            .foregroundStyle(hovered ? P.ink : P.ink2)
            .padding(.horizontal, 6)
            .frame(height: 22)
            .background(
                RoundedRectangle(cornerRadius: Theme.Radius.chip, style: .continuous)
                    .fill(hovered ? P.glassHover : Color.clear)
            )
            .contentShape(RoundedRectangle(cornerRadius: Theme.Radius.chip, style: .continuous))
        }
        .buttonStyle(TactilePressStyle())
        .onHover { hovered = $0 }
        .xdiveTooltip(tooltip, visibleTriggerLabel: label)
        .accessibilityLabel(label)
    }
}

/// Ultra-compact 24×24 glass header icon button keeping the 360pt popover header uncrowded.
private struct CompactHeaderIconButton: View {
    let icon: String
    let tooltip: String
    var shortcut: String? = nil
    var destructive = false
    var mutedAlert = false
    var isActive = false
    let action: () -> Void
    @ViewState private var hovered = false

    var body: some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(
                    mutedAlert
                        ? P.cutaway
                        : (isActive
                            ? P.canopy
                            : (destructive && hovered ? P.cutaway : (hovered ? P.ink : P.ink2)))
                )
                .frame(width: 28, height: 28)
                .glassControlFace(elevated: isActive || mutedAlert, hovered: hovered, cornerRadius: Theme.Radius.button)
                .contentShape(RoundedRectangle(cornerRadius: Theme.Radius.button, style: .continuous))
        }
        .buttonStyle(TactilePressStyle())
        .onHover { hovered = $0 }
        .xdiveTooltip(tooltip, shortcut: shortcut)
        .accessibilityLabel(tooltip)
    }
}

/// Live horizontal arrow-caret, dock/floating anchor, and live user resize dimensions
/// shared between `AppDelegate`'s borderless `PopoverPanel` and SwiftUI `PopoverView`
/// so clamping near display edges, tearing off, or edge-resizing updates seamlessly without
/// tearing down the view hierarchy.
final class PopoverAnchorState: ObservableObject {
    @Published var arrowOffsetX: CGFloat?
    @Published var isFloating: Bool = false
    @Published var isNearRedockZone: Bool = false
    @Published var customWidth: CGFloat?
    @Published var customHeight: CGFloat?
    var isMentionPickerOpen: Bool = false
    var onDismissMentionPicker: (() -> Void)?
}

/// First-mouse AppKit edge/corner resize hit-target for borderless `PopoverPanel`.
/// Sets the appropriate macOS resize cursor on hover and runs an `NSEvent` tracking loop
/// so dragging left/right/bottom edges or bottom corners resizes smoothly while keeping
/// the top caret anchored beneath the menu-bar icon.
final class PopoverResizeEdgeNSView: NSView {
    var edge: PopoverResizeEdge = .bottomRight
    var onResizeChanged: ((PopoverResizeEdge, CGPoint) -> Void)?
    var onResizeEnded: (() -> Void)?
    var onResetSize: (() -> Void)?
    var onHoverChanged: ((Bool) -> Void)?
    private var trackingAreaRef: NSTrackingArea?

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = trackingAreaRef {
            removeTrackingArea(existing)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect, .cursorUpdate],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingAreaRef = area
    }

    private func resizeCursor() -> NSCursor {
        switch edge {
        case .left, .right:
            return .resizeLeftRight
        case .bottom:
            return .resizeUpDown
        case .bottomLeft:
            if #available(macOS 15.0, *) {
                return .frameResize(position: .bottomLeft, directions: .all)
            }
            return .crosshair
        case .bottomRight:
            if #available(macOS 15.0, *) {
                return .frameResize(position: .bottomRight, directions: .all)
            }
            return .crosshair
        }
    }

    override func resetCursorRects() {
        discardCursorRects()
        addCursorRect(bounds, cursor: resizeCursor())
    }

    override func cursorUpdate(with event: NSEvent) {
        resizeCursor().set()
    }

    override func mouseEntered(with event: NSEvent) {
        resizeCursor().set()
        onHoverChanged?(true)
    }

    override func mouseExited(with event: NSEvent) {
        NSCursor.arrow.set()
        onHoverChanged?(false)
    }

    override func mouseDown(with event: NSEvent) {
        guard let window else {
            super.mouseDown(with: event)
            return
        }
        if event.clickCount == 2 {
            onResetSize?()
            return
        }
        guard let onResizeChanged else {
            super.mouseDown(with: event)
            return
        }
        let panel = window as? PopoverPanel
        panel?.beginUserResize()
        resizeCursor().push()
        defer {
            NSCursor.pop()
            panel?.endUserResize()
        }

        let startScreenPoint = NSEvent.mouseLocation
        onResizeChanged(edge, startScreenPoint)

        window.trackEvents(
            matching: [.leftMouseDragged, .leftMouseUp],
            timeout: NSEvent.foreverDuration,
            mode: .eventTracking
        ) { nextEvent, stop in
            guard let nextEvent else { return }
            switch nextEvent.type {
            case .leftMouseDragged:
                onResizeChanged(self.edge, NSEvent.mouseLocation)
            case .leftMouseUp:
                self.onResizeEnded?()
                stop.pointee = true
            default:
                break
            }
        }
    }
}

private struct PopoverResizeEdgeHandle: NSViewRepresentable {
    let edge: PopoverResizeEdge
    let onResizeChanged: (PopoverResizeEdge, CGPoint) -> Void
    let onResizeEnded: (() -> Void)?
    let onResetSize: (() -> Void)?
    var onHoverChanged: ((Bool) -> Void)? = nil

    func makeNSView(context: Context) -> PopoverResizeEdgeNSView {
        let v = PopoverResizeEdgeNSView(frame: .zero)
        v.edge = edge
        v.onResizeChanged = onResizeChanged
        v.onResizeEnded = onResizeEnded
        v.onResetSize = onResetSize
        v.onHoverChanged = onHoverChanged
        return v
    }

    func updateNSView(_ nsView: PopoverResizeEdgeNSView, context: Context) {
        nsView.edge = edge
        nsView.onResizeChanged = onResizeChanged
        nsView.onResizeEnded = onResizeEnded
        nsView.onResetSize = onResetSize
        nsView.onHoverChanged = onHoverChanged
    }
}

/// Overlay installing slim invisible resize edges (left, right, bottom) and bottom corner
/// targets along the perimeter of `PopoverView`.
private struct PopoverResizeHandlesOverlay: View {
    let topInset: CGFloat
    let onResizeChanged: (PopoverResizeEdge, CGPoint) -> Void
    let onResizeEnded: (() -> Void)?
    let onResetSize: (() -> Void)?
    let onCornerHoverChanged: (Bool) -> Void

    private let edgeThickness: CGFloat = 6
    private let cornerSize: CGFloat = 14

    var body: some View {
        ZStack {
            // Left edge
            HStack {
                PopoverResizeEdgeHandle(
                    edge: .left,
                    onResizeChanged: onResizeChanged,
                    onResizeEnded: onResizeEnded,
                    onResetSize: onResetSize
                )
                .frame(width: edgeThickness)
                .padding(.top, topInset)
                .padding(.bottom, cornerSize)
                Spacer(minLength: 0)
            }

            // Right edge
            HStack {
                Spacer(minLength: 0)
                PopoverResizeEdgeHandle(
                    edge: .right,
                    onResizeChanged: onResizeChanged,
                    onResizeEnded: onResizeEnded,
                    onResetSize: onResetSize
                )
                .frame(width: edgeThickness)
                .padding(.top, topInset)
                .padding(.bottom, cornerSize)
            }

            // Bottom edge
            VStack {
                Spacer(minLength: 0)
                PopoverResizeEdgeHandle(
                    edge: .bottom,
                    onResizeChanged: onResizeChanged,
                    onResizeEnded: onResizeEnded,
                    onResetSize: onResetSize
                )
                .frame(height: edgeThickness)
                .padding(.horizontal, cornerSize)
            }

            // Bottom-left corner
            VStack {
                Spacer(minLength: 0)
                HStack {
                    PopoverResizeEdgeHandle(
                        edge: .bottomLeft,
                        onResizeChanged: onResizeChanged,
                        onResizeEnded: onResizeEnded,
                        onResetSize: onResetSize
                    )
                    .frame(width: cornerSize, height: cornerSize)
                    Spacer(minLength: 0)
                }
            }

            // Bottom-right corner
            VStack {
                Spacer(minLength: 0)
                HStack {
                    Spacer(minLength: 0)
                    PopoverResizeEdgeHandle(
                        edge: .bottomRight,
                        onResizeChanged: onResizeChanged,
                        onResizeEnded: onResizeEnded,
                        onResetSize: onResetSize,
                        onHoverChanged: onCornerHoverChanged
                    )
                    .frame(width: cornerSize, height: cornerSize)
                }
            }
        }
    }
}

/// AppKit `NSVisualEffectView` backdrop that accepts first mouse on inactive
/// non-activating panels and cooperates with `isMovableByWindowBackground` so
/// grabbing any non-interactive margin or card background moves the floating panel.
final class DraggablePopoverVisualEffectView: NSVisualEffectView {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override var mouseDownCanMoveWindow: Bool {
        window?.isMovableByWindowBackground ?? false
    }

    override func mouseDown(with event: NSEvent) {
        if let window, window.isMovable, window.isMovableByWindowBackground {
            window.performDrag(with: event)
            return
        }
        super.mouseDown(with: event)
    }
}

/// Native macOS AppKit `.popover` visual-effect backdrop behind `P.popoverGlassBacking`
/// so content behind the menu-bar popover is softly blurred instead of bleeding through
/// raw transparency while `panel.hasShadow = true` casts a clean unclipped shadow.
private struct PopoverVisualEffectBackdrop: NSViewRepresentable {
    func makeNSView(context: Context) -> DraggablePopoverVisualEffectView {
        let v = DraggablePopoverVisualEffectView()
        v.material = .popover
        v.blendingMode = .behindWindow
        v.state = .active
        return v
    }

    func updateNSView(_ nsView: DraggablePopoverVisualEffectView, context: Context) {
        nsView.material = .popover
        nsView.blendingMode = .behindWindow
        nsView.state = .active
    }
}

/// Host wrapper for `PopoverPanel`: relays live layout size changes back to
/// AppKit so the arrow tip stays pinned beneath the menu-bar icon while
/// macOS WindowServer (`panel.hasShadow = true`) casts a native unclipped shadow
/// around `PopoverBubbleShape`'s alpha channel.
struct PopoverPanelHostView: View {
    @ObservedObject var anchor: PopoverAnchorState
    let buildContent: (CGFloat?, Bool, Bool, CGFloat?, CGFloat?) -> PopoverView
    let onSizeChange: (CGSize) -> Void

    var body: some View {
        buildContent(anchor.arrowOffsetX, anchor.isFloating, anchor.isNearRedockZone, anchor.customWidth, anchor.customHeight)
            .onGeometryChange(for: CGSize.self, of: { $0.size }) { size in
                guard size.width > 0, size.height > 0 else { return }
                onSizeChange(size)
            }
            .padding(.top, PopoverPlacement.shadowTop)
            .padding(.bottom, PopoverPlacement.shadowBottom)
            .padding(.horizontal, PopoverPlacement.shadowHorizontal)
    }
}

/// Metrics & pure scroll-overflow math for chat stream progressive opacity + blur edges.
/// Mirrors `SettingsTopScrollFadeScrim` (Raycast-grade progressive translucency, never a hard opaque wall).
enum ChatStreamScrollFadeMetrics {
    static let topFadeHeight: CGFloat = 46
    static let bottomFadeHeight: CGFloat = 44
    static let fadeStartOverflow: CGFloat = 2
    static let fadeFullOverflow: CGFloat = 24
    static let topBlurMaxOpacity: Double = 0.72
    static let bottomBlurMaxOpacity: Double = 0.66

    static let edgeBlurMaskStops: [(location: CGFloat, opacity: Double)] = [
        (0.00, 0.88),
        (0.48, 0.44),
        (1.00, 0.00),
    ]

    static func progress(forOverflow overflow: CGFloat) -> Double {
        guard fadeFullOverflow > fadeStartOverflow else {
            return overflow > fadeStartOverflow ? 1.0 : 0.0
        }
        return min(1.0, max(0.0, Double((overflow - fadeStartOverflow) / (fadeFullOverflow - fadeStartOverflow))))
    }

    static func edgeProgress(
        contentOffsetY: CGFloat,
        topInset: CGFloat,
        contentHeight: CGFloat,
        viewportHeight: CGFloat
    ) -> ChatStreamScrollEdgeProgress {
        let topOverflow = max(0, contentOffsetY + topInset)
        let bottomOverflow = max(0, contentHeight - viewportHeight - topOverflow)
        return ChatStreamScrollEdgeProgress(
            top: progress(forOverflow: topOverflow),
            bottom: progress(forOverflow: bottomOverflow)
        )
    }
}

struct ChatStreamScrollEdgeProgress: Equatable, Sendable {
    var top: Double = 0
    var bottom: Double = 0
}

/// Applies smooth 6-stop under-glass dissolution to true `0.00` alpha at both the top
/// and bottom edges of the message stream whenever messages
/// overflow, eliminating any harsh flat horizontal cut line or 100%-opacity container edge.
struct ChatStreamScrollFadeModifier: ViewModifier {
    var staticTopProgress: Double? = nil
    var staticBottomProgress: Double? = nil

    @State private var dynamicProgress = ChatStreamScrollEdgeProgress()

    private var activeTop: Double {
        min(1.0, max(0.0, staticTopProgress ?? dynamicProgress.top))
    }

    private var activeBottom: Double {
        min(1.0, max(0.0, staticBottomProgress ?? dynamicProgress.bottom))
    }

    @ViewBuilder
    private func applySoftScrollEdge<V: View>(_ view: V) -> some View {
        if #available(macOS 26.0, *) {
            view.scrollEdgeEffectStyle(.soft, for: [.top, .bottom])
        } else {
            view
        }
    }

    @ViewBuilder
    private func applyScrollGeometryTracking<V: View>(_ view: V) -> some View {
        if staticTopProgress != nil || staticBottomProgress != nil {
            view
        } else if #available(macOS 15.0, *) {
            view.onScrollGeometryChange(for: ChatStreamScrollEdgeProgress.self) { geo in
                let raw = ChatStreamScrollFadeMetrics.edgeProgress(
                    contentOffsetY: geo.contentOffset.y,
                    topInset: geo.contentInsets.top,
                    contentHeight: geo.contentSize.height,
                    viewportHeight: geo.containerSize.height
                )
                return ChatStreamScrollEdgeProgress(
                    top: (raw.top * 20).rounded() / 20,
                    bottom: (raw.bottom * 20).rounded() / 20
                )
            } action: { _, next in
                guard abs(dynamicProgress.top - next.top) > 0.01
                    || abs(dynamicProgress.bottom - next.bottom) > 0.01 else { return }
                withAnimation(Theme.Motion.snappy) {
                    dynamicProgress = next
                }
            }
        } else {
            view
        }
    }

    func body(content: Content) -> some View {
        let top = activeTop
        let bottom = activeBottom

        applyScrollGeometryTracking(applySoftScrollEdge(content))
            .mask {
                VStack(spacing: 0) {
                    LinearGradient(
                        stops: [
                            .init(color: Color.black.opacity(1.0 - 1.00 * top), location: 0.00),
                            .init(color: Color.black.opacity(1.0 - 1.00 * top), location: 0.18),
                            .init(color: Color.black.opacity(1.0 - 0.88 * top), location: 0.38),
                            .init(color: Color.black.opacity(1.0 - 0.54 * top), location: 0.62),
                            .init(color: Color.black.opacity(1.0 - 0.18 * top), location: 0.84),
                            .init(color: Color.black, location: 1.00),
                        ],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                    .frame(height: ChatStreamScrollFadeMetrics.topFadeHeight)

                    Color.black

                    LinearGradient(
                        stops: [
                            .init(color: Color.black, location: 0.00),
                            .init(color: Color.black.opacity(1.0 - 0.18 * bottom), location: 0.16),
                            .init(color: Color.black.opacity(1.0 - 0.54 * bottom), location: 0.38),
                            .init(color: Color.black.opacity(1.0 - 0.88 * bottom), location: 0.62),
                            .init(color: Color.black.opacity(1.0 - 1.00 * bottom), location: 0.82),
                            .init(color: Color.black.opacity(1.0 - 1.00 * bottom), location: 1.00),
                        ],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                    .frame(height: ChatStreamScrollFadeMetrics.bottomFadeHeight)
                }
            }
    }
}

// MARK: - Fluid Blur-In Word Streaming & Voice Wavelength Emanation

/// Wrapping horizontal layout placing stable word tokens neatly across lines without
/// shifting or recreating already-settled words as new streaming deltas arrive.
private struct FluidBlurWordFlowLayout: Layout {
    var spacingX: CGFloat = 3.5
    var spacingY: CGFloat = 2.0

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let maxWidth = proposal.width ?? .infinity
        var lineWidth: CGFloat = 0
        var lineHeight: CGFloat = 0
        var totalHeight: CGFloat = 0
        var maxLineWidth: CGFloat = 0

        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if lineWidth > 0 && lineWidth + spacingX + size.width > maxWidth {
                maxLineWidth = max(maxLineWidth, lineWidth)
                totalHeight += lineHeight + spacingY
                lineWidth = size.width
                lineHeight = size.height
            } else {
                lineWidth = lineWidth > 0 ? (lineWidth + spacingX + size.width) : size.width
                lineHeight = max(lineHeight, size.height)
            }
        }
        maxLineWidth = max(maxLineWidth, lineWidth)
        totalHeight += lineHeight
        return CGSize(width: maxWidth.isFinite ? min(maxWidth, maxLineWidth) : maxLineWidth, height: totalHeight)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX
        var y = bounds.minY
        var lineHeight: CGFloat = 0

        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if x > bounds.minX && x + spacingX + size.width > bounds.maxX {
                x = bounds.minX
                y += lineHeight + spacingY
                lineHeight = 0
            } else if x > bounds.minX {
                x += spacingX
            }
            subview.place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(size))
            x += size.width
            lineHeight = max(lineHeight, size.height)
        }
    }
}

// MARK: - Safe Inline Markdown Rendering (aliases RoomMarkdownText)

private struct FluidBlurWordTokenView: View {
    let word: String
    let fontSize: CGFloat
    let weight: Font.Weight
    let isItalic: Bool
    let isCode: Bool
    let textColor: Color
    let animateIn: Bool
    let blurRadius: CGFloat
    let yOffset: CGFloat
    let duration: Double
    let delay: Double

    @State private var revealed: Bool

    init(
        word: String,
        fontSize: CGFloat,
        weight: Font.Weight,
        isItalic: Bool = false,
        isCode: Bool = false,
        textColor: Color,
        animateIn: Bool,
        blurRadius: CGFloat,
        yOffset: CGFloat,
        duration: Double,
        delay: Double = 0
    ) {
        self.word = word
        self.fontSize = fontSize
        self.weight = weight
        self.isItalic = isItalic
        self.isCode = isCode
        self.textColor = textColor
        self.animateIn = animateIn
        self.blurRadius = blurRadius
        self.yOffset = yOffset
        self.duration = duration
        self.delay = delay
        self._revealed = State(initialValue: !animateIn)
    }

    private var tokenFont: Font {
        if isCode {
            return .system(size: max(10.5, fontSize - 0.5), weight: weight, design: .monospaced)
        }
        let base = Font.system(size: fontSize, weight: weight)
        return isItalic ? base.italic() : base
    }

    var body: some View {
        Text(word)
            .font(tokenFont)
            .foregroundStyle(textColor)
            .lineLimit(1)
            .fixedSize()
            .opacity(revealed ? 1.0 : 0.0)
            .blur(radius: revealed ? 0.0 : blurRadius)
            .offset(y: revealed ? 0.0 : yOffset)
            .onAppear {
                guard animateIn, !revealed else { return }
                withAnimation(.easeOut(duration: duration).delay(delay)) {
                    revealed = true
                }
            }
    }
}

/// Reusable Screen Look fluid word-by-word blur-in streaming text view.
/// Splits text into stable indexed word tokens so already-settled words never jump or
/// flicker, while newly arriving words bloom cleanly from blurred/offset transparent into
/// crisp opaque text with inline Markdown styling (respecting `reduceMotion`).
struct FluidBlurStreamingText: View {
    let text: String
    var isStreaming: Bool = true
    var fontSize: CGFloat = 12.5
    var weight: Font.Weight = .regular
    var textColor: Color = P.ink
    var reduceMotion: Bool = false
    var emanation: Bool = false

    static func tokens(from raw: String) -> [String] {
        RoomMarkdownText.streamingTokens(from: raw).map(\.text)
    }

    private var blurRadius: CGFloat { emanation ? 5.0 : 4.0 }
    private var yOffset: CGFloat { emanation ? 6.0 : 3.0 }
    private var duration: Double { emanation ? 0.24 : 0.24 }

    var body: some View {
        let styledTokens = RoomMarkdownText.streamingTokens(from: text)
        if styledTokens.isEmpty {
            EmptyView()
        } else {
            FluidBlurWordFlowLayout(spacingX: 3.5, spacingY: 2.0) {
                ForEach(Array(styledTokens.enumerated()), id: \.offset) { index, token in
                    let effectiveWeight: Font.Weight = token.isBold ? .semibold : weight
                    let microDelay = (isStreaming && !reduceMotion) ? min(Double(index % 6) * 0.018, 0.09) : 0.0
                    FluidBlurWordTokenView(
                        word: token.text,
                        fontSize: fontSize,
                        weight: effectiveWeight,
                        isItalic: token.isItalic,
                        isCode: token.isCode,
                        textColor: textColor,
                        animateIn: isStreaming && !reduceMotion,
                        blurRadius: blurRadius,
                        yOffset: yOffset,
                        duration: duration,
                        delay: microDelay
                    )
                }
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(text)
        }
    }
}
