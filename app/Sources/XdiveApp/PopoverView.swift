import ScreenLookMacChrome
import XdiveClient
import XdiveCore
import SwiftUI
import TrillionScreens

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
    static let composerRailInset: CGFloat = 8
    static let composerTrayRadius: CGFloat = Theme.Radius.concentricOuter(inner: ScreenLookControlMetrics.cornerRadius, inset: composerRailInset) // 16pt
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
    /// While the list of AIs is there.
    static let maxListHeight: CGFloat = 700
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
        customHeight: CGFloat?,
        listIsTall: Bool
    ) -> CGFloat {
        if expandedSectionOpen, let customHeight {
            return clampedHeight(customHeight, screenLimit: screenMaxHeight)
        }
        let cap = listIsTall ? maxListHeight : expandedSectionOpen ? maxExpandedChatHeight : maxCompactHeight
        return min(screenMaxHeight, cap)
    }

    /// How tall the panel may be as it stands now. The one way it's opened and resized by: with a limit of its own for the
    /// first moment, a long list lost its top and bottom.
    static func ceiling(for state: AppState, screenMaxHeight: CGFloat) -> CGFloat {
        maxHeightCeiling(
            screenMaxHeight: screenMaxHeight,
            expandedSectionOpen: state.coordinatorChatExpanded || state.addPeerLauncherOpen,
            customHeight: state.popoverCustomHeight,
            listIsTall: state.showsAIs
        )
    }

    @ObservedObject var state: AppState
    /// Watched on its own: who is where, and who hears you, changes without anything else changing.
    @ObservedObject private var aiList: AIList
    @ObservedObject private var soundEngine: SoundFeedbackEngine = .shared
    @ObservedObject private var cursorVisibility: CursorSettings = .shared
    @ObservedObject private var peerReply: PeerReplyRequest = .shared
    @StateObject private var hoverPopoverGroup = ScreenLookHoverPopoverGroup.xdive()
    /// Why the last message went to nobody. It is over once you choose somebody else.
    @State private var nobodyGotIt: String?
    var openSettings: () -> Void = {}
    var openHarnessesSettings: ((String?) -> Void)? = nil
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
    var registerCloseInFront: ((@escaping () -> Bool) -> Void)? = nil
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
    @ViewState private var resizeGripHovered = false
    @ViewState private var focusedActorID: String?
    @ViewState private var targetedActorIDs: [String] = []
    @ViewState private var pressed: Task<Void, Never>? = nil
    /// Whom Live narrowed the choice from, and to whom.
    @ViewState private var beforeLive: (chosen: [String], live: [String])?
    @ViewState private var selectedKindFilter: String? = nil
    @ViewState private var liveBurstExpanded: Bool = false
    @ViewState private var showAddPeerLauncher: Bool
    @ViewState private var showRoomSwitcherCard: Bool = false
    @ViewState private var inviteCopied = false
    @ViewState private var showShareQRPopover = false
    @ViewState private var dropTargetActor: ActorSeen? = nil
    @ViewState private var quickDropText: String = ""
    @ViewState private var quickDropSending = false
    @ViewState private var installedHarnesses: [InstalledHarnessItem] = []
    @ViewState private var loadingHarnesses = false
    @ViewState private var harnessesByActorID: [String: [InstalledHarnessItem]] = [:]
    @ViewState private var loadingHarnessesActorIDs: Set<String> = []
    @FocusState private var inlineComposerFocused: Bool
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.popoverShotStatic) private var shotStatic

    init(
        state: AppState,
        openSettings: @escaping () -> Void = {},
        openHarnessesSettings: ((String?) -> Void)? = nil,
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
        registerCloseInFront: ((@escaping () -> Bool) -> Void)? = nil,
        onOpenSurfaceViewer: (([ActorSeen]) -> Void)? = nil
    ) {
        self.state = state
        _aiList = ObservedObject(wrappedValue: state.aiList)
        self.openSettings = openSettings
        self.openHarnessesSettings = openHarnessesSettings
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
        self.registerCloseInFront = registerCloseInFront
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
        guard coordinatorChatExpanded || showAddPeerLauncher else { return nil }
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
            customHeight: preferredHeight ?? state.popoverCustomHeight,
            listIsTall: state.showsAIs
        )
    }

    private var connectedActorNames: Set<String> {
        state.connectedActorNames
    }

    private var liveAgents: ActiveActors.Strip {
        ActiveActors.strip(from: state.shownActors, connectedNames: connectedActorNames)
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

    private var targetedActors: [ActorSeen] {
        guard !targetedActorIDs.isEmpty else { return [] }
        let byID = Dictionary(uniqueKeysWithValues: liveAgents.visible.map { ($0.id, $0) })
        return targetedActorIDs.compactMap { byID[$0] }
    }

    /// An empty list is everybody. `nobody` is a group nobody is in, so that no word for it goes to everybody.
    static func syncTargetedActorsPayload(_ ids: [String], nobody: Bool = false) -> [String: Any] {
        [
            "op": "set_targeted_actors",
            "targeted_actor_ids": ids,
            "nobody": nobody,
        ]
    }

    private func syncTargetedActorsToBrain(_ ids: [String]) {
        let socketPath = state.controlSocketPath
        let send = state.controlSocketSend
        let payload = Self.syncTargetedActorsPayload(ids, nobody: ids.isEmpty && aiList.whoHears != .everybody)
        Task {
            _ = try? await send(socketPath, payload, 4.0)
        }
    }

    private func clearTargets() {
        withAnimation(Theme.Motion.snappy) {
            aiList.letGo()
            targetedActorIDs = []
            focusedActorID = nil
        }
        syncTargetedActorsToBrain([])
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

    /// A toast's Reply: aim the message box at the peer who spoke.
    private func answerRequestedPeer(_ message: RoomToastMessage?) {
        guard let message, !shotStatic else { return }
        peerReply.message = nil
        if let peer = PeerReplyRequest.peer(for: message, in: state.actors) {
            focusChatHere(for: peer)
        }
    }

    private func focusChatHere(for actor: ActorSeen) {
        hoverPopoverGroup.dismissAll(recordWarmTimestamp: false)
        withAnimation(Theme.Motion.snappy) {
            aiList.hears([AIList.key(of: actor)])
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
        withAnimation(Theme.Motion.snappy) { aiList.letGo(of: AIList.key(of: actor)) }
        Task { @MainActor in
            let removed = await state.stopPeer(peerID: actor.id)
            if !removed {
                state.leaveCall(for: actor)
            }
        }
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

            if let decision = state.pendingDecisions.first(where: { asker(of: $0) == nil }) {
                ScreenOpener.open("screen:xdive/peer-decision-card") { peerDecisionCard(decision) }
            }

            if let note = state.brainNote, state.status != .connected, !hasConnectedLiveAgents {
                ScreenOpener.open("screen:xdive/connection-notice") { brainProblem(note) }
            }

            if let note = state.talkMovedNote ?? state.shortcutNote {
                ScreenOpener.open("screen:xdive/talk-moved-notice") { shortcutNotice(note, dismissable: state.talkMovedNote != nil) }
            }
            if let note = state.updateNote {
                ScreenOpener.open("screen:xdive/update-notice") { updateNotice(note) }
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
            let bottomChrome: CGFloat = state.current != nil ? 0 : (liveAgents.visible.isEmpty ? 50 : 108)
            let chromeHeight: CGFloat = arrowH + 32 + 28 + 10 + 28 + 10 + bottomChrome
            let maxMiddle = max(100, (maxH - chromeHeight).rounded(.down))
            if state.showsAIs, !coordinatorChatExpanded, !showAddPeerLauncher, !showRoomSwitcherCard {
                GivesWay(most: maxMiddle) { measured }
            } else if middleContentHeight > maxMiddle {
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

            if !liveAgents.visible.isEmpty && state.current == nil {
                peerComposerSection
            } else if state.current == nil {
                askField
            }
        }
        .padding(.top, activeArrowHeight + 16)
        .padding(.horizontal, 16)
        .padding(.bottom, 16)
        .frame(width: width, alignment: .top)
        .frame(height: customHeight, alignment: .top)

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
        .popoverBubble(bubbleShape, edge: isNearRedockZone ? P.canopy.opacity(0.85) : nil, blurs: !shotStatic) {
            // Continuous optical prism refraction flowing smoothly from the triangle
            // tip (y = 0) down through the header and softly fading to 0 around y = 140pt.
            // Never clipped internally — the outer PopoverBubbleShape is the single clip.
            prismaticEdgeRefraction(width: width)
                .frame(width: width)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        } beneath: {
            if !shotStatic && onHeaderDragChanged != nil {
                ScreenLookPopoverDragHandle(
                    isFloating: isFloating,
                    onDragChanged: onHeaderDragChanged,
                    onDragEnded: onHeaderDragEnded
                )
                .frame(width: width, height: activeArrowHeight + 8)
            }
        }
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
        .background { Color.clear.modifier(ScreenMark(corner: Self.cornerRadius)).padding(.top, activeArrowHeight) }
        .animation(.easeOut(duration: 0.18), value: stepsExpanded)
        .animation(Theme.Motion.snappy, value: coordinatorChatExpanded)
        .animation(Theme.Motion.snappy, value: focusedActorID)
        .onAppear {
            registerDismissMentionPicker? {
                dismissMentionPicker()
            }
            registerCloseInFront? { [hoverPopoverGroup] in Self.closeInFront(of: hoverPopoverGroup) }
            onMentionPickerOpenChanged?(isMentionPickerVisible)
            state.setRoomChatExpanded(coordinatorChatExpanded)
            answerRequestedPeer(peerReply.message)
        }
        .onChange(of: peerReply.message) { _, message in
            answerRequestedPeer(message)
        }
        .onDisappear {
            hoverPopoverGroup.dismissAll(recordWarmTimestamp: false)
        }
        .onChange(of: aiList.whoHears) {
            if nobodyGotIt != nil, state.peerDispatchError == nobodyGotIt { state.peerDispatchError = nil }
            nobodyGotIt = nil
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
                sendInlineChatMessage(spoken: clean)
                inlineChatDraft = ""
            } else {
                inlineComposerFocused = true
            }
        }
        .onChange(of: state.voiceCaptureMode) { oldMode, newMode in
            func choose(_ ids: [String]) {
                targetedActorIDs = ids
                focusedActorID = ids.count == 1 ? ids.first : nil
                syncTargetedActorsToBrain(ids)
            }
            if newMode == .liveDuplex, oldMode != .liveDuplex {
                let hear = Set(liveAgents.visible.filter { ActorCapabilities.supportsLiveStream($0) }.map(\.id))
                let live = targetedActorIDs.filter(hear.contains)
                // Whoever was chosen stays chosen when none of them hears Live: an empty list would be everybody.
                guard !live.isEmpty, live != targetedActorIDs else { return }
                beforeLive = (targetedActorIDs, live)
                choose(live)
            } else if oldMode == .liveDuplex, newMode != .liveDuplex, let before = beforeLive {
                beforeLive = nil
                let back = TeammatesSelection.prune(before.chosen, keeping: Set(liveAgents.visible.map(\.id)))
                // Somebody chosen during Live stays chosen.
                if targetedActorIDs == before.live, !back.isEmpty { choose(back) }
            }
        }
        .popover(item: $dropTargetActor, arrowEdge: .bottom) { target in
            ScreenOpener.open("screen:xdive/quick-drop-popover") { quickDropPopoverView(for: target) }
        }
    }

    private var noticesPopoverView: some View {
        NoticeList { noticeAction($0, $1, $2) }
            .frame(width: 340)
            .frame(maxHeight: 420)
    }

    /// A row's press or button. A file opens the tray. Reply aims the message box at its speaker, as the message card's
    /// Reply does. A choice answers the question. Any other press opens that AI, as pressing it in the app's list does.
    private func noticeAction(_ record: NoticeRecord, _ action: NoticeAction, _ words: String?) {
        if record.kind == "transfer" {
            hoverPopoverGroup.toggleClickPin(id: "drops")
        } else if action.id == "reply" {
            PeerReplyRequest.shared.message = RoomToastMessage(
                id: UUID().uuidString, speakerID: record.about ?? "", speakerName: record.title, provider: record.face?.provider,
                harness: nil, model: nil, sessionTitle: nil, text: record.detail ?? "", timestamp: Date())
        } else if record.id.hasPrefix("needs:"), let id = record.about {
            Task { @MainActor in
                guard await !state.respondToDecision(id: id, choice: action.id) else { return }
                await state.refreshPendingDecisions()
                NoticeFeed.shared.answerNotTaken(id, stillAsked: state.pendingDecisions.contains { $0.id == id })
            }
        } else if let actor = state.actors.first(where: { NoticeFeed.rowID(of: $0) == record.id }) {
            focusChatHere(for: actor)
        }
    }

    private struct NoticeList: View {
        let onAction: (NoticeRecord, NoticeAction, String?) -> Void
        @ObservedObject private var icons = AppIcons.shared

        var body: some View {
            NoticeCenterView(center: NoticeFeed.shared.center, faces: .xdive, onAction: onAction)
        }
    }

    /// The count on a header button: the bell's and the tray's share this one view.
    private struct HeaderCountBadge: View {
        let count: Int

        var body: some View {
            if count > 0 {
                Text("\(min(count, 99))")
                    .font(.system(size: 8.5, weight: .bold))
                    .foregroundStyle(Color.white)
                    .padding(.horizontal, 3.5)
                    .frame(minWidth: 13, minHeight: 13)
                    .background(Capsule().fill(P.canopy))
                    .offset(x: 2, y: -1)
                    .allowsHitTesting(false)
            }
        }
    }

    /// The bell: the list's unread count on the same header button the tray uses.
    private struct NoticeBellButton: View {
        @ObservedObject var center: NoticeCenter
        let isOpen: Bool
        let action: () -> Void

        var body: some View {
            ScreenLookTactileButton(symbol: "bell", variant: .subtle, isOpen: isOpen, tint: center.unreadCount > 0 ? P.canopy : nil) {
                action()
            }
            .overlay(alignment: .topTrailing) { HeaderCountBadge(count: center.unreadCount) }
            .accessibilityLabel(center.unreadCount > 0 ? "Notifications, \(center.unreadCount) unread" : "Notifications")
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
                                ScreenLookTactileButton(title: "Done", variant: .secondary) {
                                    Task { _ = await state.acknowledgeDrop(dropID: drop.id) }
                                }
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
                ScreenLookTactileButton(title: "Cancel", variant: .secondary) {
                    dropTargetActor = nil
                }
                ScreenLookTactileButton(title: "Drop", variant: .primary, isBusy: quickDropSending) {
                    submitQuickDrop(to: actor)
                }
                .disabled(quickDropText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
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
                ScreenOpener.open("screen:xdive/problem-or-answer-card") { problemCard(a) }
            }
            if let t = state.current {
                ScreenOpener.open("screen:xdive/task-card") { now(t) }
            }
        }
    }

    var statusText: (word: String, color: Color, pulsing: Bool) {
        switch state.status {
        case .off:
            // Before the yes to "May your AIs see your screen?" there is no session, and AIs can come all the same.
            return state.letsAIsIn || !state.servesOnly && hasConnectedLiveAgents ? ("Ready", P.landed, false) : ("Offline", P.ink3, false)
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
        // The status only speaks up when something is wrong; "Ready" is never news.
        let showProblem = status.word != "Ready" && (state.status != .connected || state.menuBarActivity.displayLabel == .error)
        let partyDesc = state.partyPresence.currentDescriptor
        let partyTint: Color? = {
            switch state.partyPresence.effectiveMode {
            case "open": return P.landed
            case "lock": return P.cutaway
            default: return nil
            }
        }()
        let voiceMuted = state.voiceMuted || state.voiceVolume <= 0.001
        let sfxMuted = !soundEngine.enabled || soundEngine.packID == SoundFeedbackEngine.silentPackID || soundEngine.volume <= 0.001
        let allOutputMuted = voiceMuted && sfxMuted
        let soundActive = hoverPopoverGroup.activeID == "sound"
        let inviteActive = hoverPopoverGroup.activeID == "invite"
        let handActive = hoverPopoverGroup.activeID == "hand"
        let dropsActive = hoverPopoverGroup.activeID == "drops"
        let noticesActive = hoverPopoverGroup.activeID == "notices"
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

            HStack(spacing: ScreenLookControlMetrics.gap) {
                // Invite (unified hover + direct-click popover)
                ScreenLookTactileButton(
                    title: inviteCopied ? "Copied" : "Invite",
                    symbol: inviteCopied ? "checkmark" : "paperplane",
                    variant: .subtle,
                    isOpen: inviteActive,
                    tint: inviteCopied ? P.landed : nil
                ) {
                    ensureInviteLinkReady()
                    hoverPopoverGroup.toggleClickPin(id: "invite")
                }
                .onHover { if $0 { ensureInviteLinkReady() } }
                .screenLookHoverPopover(id: "invite", group: hoverPopoverGroup, arrowEdge: .top, enabled: !shotStatic, handlesTap: false) {
                    ScreenOpener.open("screen:xdive/invite-popover") {
                        InviteHoverPopoverView(
                            surfaceShare: state.surfaceShare,
                            roomDisplayName: state.activeRoomDisplayName,
                            controlSocketPort: state.controlSocketPort,
                            inviteCopied: $inviteCopied,
                            showShareQRPopover: $showShareQRPopover,
                            // Otherwise this closes, and the list with it, as soon as the pointer moves onto the list.
                            onShareListOpenChanged: { hoverPopoverGroup.isInteracting = $0 }
                        )
                    }
                }
                .accessibilityLabel(inviteCopied ? "Copied invite" : "Invite anyone to this room")

                // Hand / Screen access (unified hover + direct-click popover)
                if !showProblem {
                    ScreenLookTactileButton(symbol: partyDesc.symbol, variant: .subtle, isOpen: handActive, tint: partyTint) {
                        hoverPopoverGroup.toggleClickPin(id: "hand")
                    }
                    .screenLookHoverPopover(id: "hand", group: hoverPopoverGroup, arrowEdge: .top, enabled: !shotStatic, handlesTap: false) {
                        ScreenOpener.open("screen:xdive/screen-access-popover") {
                            PartyPresenceHoverContent(controller: state.partyPresence) {
                                hoverPopoverGroup.dismiss(id: "hand")
                            }
                        }
                    }
                    .accessibilityLabel("Screen access: \(partyDesc.plainLabel)")
                }

                // Notifications list (unified hover + direct-click popover), left of the tray
                NoticeBellButton(center: NoticeFeed.shared.center, isOpen: noticesActive) {
                    hoverPopoverGroup.toggleClickPin(id: "notices")
                }
                .screenLookHoverPopover(id: "notices", group: hoverPopoverGroup, arrowEdge: .top, enabled: !shotStatic, handlesTap: false) {
                    ScreenOpener.open("screen:xdive/notifications-popover") { noticesPopoverView }
                }

                // Drops inbox (unified hover + direct-click popover)
                ScreenLookTactileButton(symbol: "tray", variant: .subtle, isOpen: dropsActive, tint: state.unreadDropsCount > 0 ? P.canopy : nil) {
                    if !shotStatic {
                        Task { _ = await state.refreshDropsInbox() }
                    }
                    hoverPopoverGroup.toggleClickPin(id: "drops")
                }
                .overlay(alignment: .topTrailing) { HeaderCountBadge(count: state.unreadDropsCount) }
                .onHover { hovering in
                    if hovering && !shotStatic {
                        Task { _ = await state.refreshDropsInbox() }
                    }
                }
                .screenLookHoverPopover(id: "drops", group: hoverPopoverGroup, arrowEdge: .top, enabled: !shotStatic, handlesTap: false) {
                    ScreenOpener.open("screen:xdive/drops-inbox-popover") { dropsInboxPopoverView }
                }
                .accessibilityLabel(state.unreadDropsCount > 0 ? "Drops inbox, \(state.unreadDropsCount) unread" : "Drops inbox")

                // Sound mixer + per-peer mute toggles (unified hover + direct-click popover)
                ScreenLookTactileButton(
                    symbol: allOutputMuted ? "speaker.slash.fill" : "speaker.wave.2.fill",
                    variant: .subtle,
                    isActive: allOutputMuted,
                    isOpen: soundActive,
                    tint: allOutputMuted ? P.cutaway : nil
                ) {
                    hoverPopoverGroup.toggleClickPin(id: "sound")
                }
                .screenLookHoverPopover(id: "sound", group: hoverPopoverGroup, arrowEdge: .top, enabled: !shotStatic, handlesTap: false) {
                    ScreenOpener.open("screen:xdive/sound-mixer-popover") {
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
                    }
                    .frame(width: 276)
                }
                .accessibilityLabel("Adjust AI voice, sound effects, and peer mutes")

                // Mic Mute appears ONLY while Live is on
                if isLiveOn {
                    ScreenLookTactileButton(
                        symbol: state.isMicMuted ? "mic.slash.fill" : "mic.fill",
                        variant: .subtle,
                        isActive: state.isMicMuted,
                        tint: state.isMicMuted ? P.cutaway : nil
                    ) {
                        if !state.pressedByAnAI() { state.toggleMicMute() }
                    }
                    .xdiveTooltip(Self.micMuteTooltip(isMicMuted: state.isMicMuted))
                    .accessibilityLabel(Self.micMuteTooltip(isMicMuted: state.isMicMuted))
                }

                ScreenLookTactileButton(
                    symbol: cursorVisibility.showsEverybody ? "eye" : "eye.slash",
                    variant: .subtle,
                    isActive: !cursorVisibility.showsEverybody,
                    tint: cursorVisibility.showsEverybody ? nil : P.cutaway
                ) {
                    cursorVisibility.toggleEverybody()
                }
                .iconTooltip(Self.allCursorsTooltip(showAll: cursorVisibility.showsEverybody))

                if AIDesktops.areOn, !liveAgents.visible.isEmpty {
                    ScreenLookTactileButton(symbol: "square.grid.2x2", variant: .subtle) {
                        openSurfaceViewer(targetedActors.isEmpty ? liveAgents.visible : targetedActors)
                    }
                    .iconTooltip(targetedActors.isEmpty ? "View all live actor surfaces" : "View \(targetedActors.count) selected actor surfaces")
                }

                if let onToggleDock {
                    ScreenLookTactileButton(symbol: isFloating ? "pin.slash" : "pin", variant: .subtle, isActive: isFloating) {
                        onToggleDock()
                    }
                    .iconTooltip(isFloating ? "Unpin & dock back to menu bar" : "Pin as floating panel")
                }

                ScreenLookTactileButton(symbol: "gearshape", variant: .subtle, action: openSettings)
                    .iconTooltip("Settings", shortcut: "⌘,")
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

    private var composerPlaceholder: String { aiList.nobodyHears ?? "Message \(aiList.hearersByName)…" }

    /// In the place of the placeholder while you talk: your words so far, who got the last ones, or who hears you.
    private var talkLine: String? {
        if state.listening || state.live, state.voiceCaptureMode != .liveDuplex, let soon = state.hearsSoon { return soon }
        guard state.voiceCaptureMode == .turnTalk else { return state.whoGotIt }
        if !state.liveVoicePartialText.isEmpty { return state.liveVoicePartialText }
        if let got = state.whoGotIt { return got }
        if state.isMicMuted { return "Nobody hears you while the microphone is muted…" }
        if state.listeningOff { return "Nobody hears you while xDive is paused…" }
        if state.getsReadyToHear { return "One moment, getting ready to hear you…" }
        return aiList.nobodyHears ?? Self.whoHears(targetedActors.map(\.name))
    }

    static func whoHears(_ names: [String]) -> String {
        guard let name = names.first else { return "Say a name, or click somebody…" }
        if names.count > 1 { return "\(names.count) AIs hear you…" }
        let short = ActiveActors.shortName(for: name)
        return "\(short.isEmpty ? name : short) hears you…"
    }

    /// Whoever writes already meant to write, and the click only says to whom.
    private func talk(with ids: [String], pressedAFace: Bool = true) {
        guard !state.pressedByAnAI() else { return }  // an AI may choose somebody, and the microphone stays as it is
        // The card of an AI chooses it, too, on the way to "Message" and "Open in". Those take this back in the same moment.
        pressed?.cancel()
        pressed = Task { @MainActor in
            guard !Task.isCancelled, ids.count != 1 || inlineChatDraft.isEmpty else { return }
            state.talk(with: ids, pressedAFace: pressedAFace)
        }
    }

    @ViewBuilder
    private var roomHeaderTitle: some View {
        // As many as one sees: helpers stand with the AI that started them.
        let visibleCount = max(0, liveAgents.visible.count - aiList.helpersHere)
        let titleText = state.showsAllRooms ? "All rooms · \(visibleCount)" : state.rooms.count > 1
            ? "\(state.activeRoomDisplayName) · \(visibleCount)"
            : "Room · \(visibleCount) here"
        ScreenLookTactileButton(title: titleText, variant: .subtle, isOpen: showRoomSwitcherCard, opensMenu: true, truncates: true) {
            withAnimation(Theme.Motion.snappy) {
                showRoomSwitcherCard.toggle()
            }
            if showRoomSwitcherCard {
                Task { @MainActor in
                    await state.refreshRooms()
                }
            }
        }
        .accessibilityLabel("Switch or create room")
    }

    @ViewBuilder
    private var roomSwitcherCard: some View {
        let roomsList = state.rooms.isEmpty
            ? [RoomSummary(id: "main", name: "Main", peerCount: liveAgents.visible.count, shared: state.surfaceShare.isLive)]
            : state.rooms
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Text("Rooms")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(P.ink)
                Spacer(minLength: 4)
                ScreenLookTactileButton(title: "New room", symbol: "plus", variant: .subtle) {
                    withAnimation(Theme.Motion.snappy) {
                        showRoomSwitcherCard = false
                    }
                    state.promptCreateRoom()
                }
            }

            VStack(spacing: 2) {
                allRoomsRow
                ForEach(roomsList) { room in
                    let isCurrent = !state.showsAllRooms && room.id == state.activeRoomID
                    HStack(spacing: 6) {
                        Button {
                            clearTargets()
                            withAnimation(Theme.Motion.snappy) {
                                state.goToRoom(room.id)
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

                        ScreenLookTactileButton(symbol: "pencil", variant: .subtle) {
                            showRoomSwitcherCard = false
                            state.promptRenameRoom(room: room)
                        }
                        .iconTooltip("Rename \(room.name)")
                    }
                    .padding(.leading, 8)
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

    private var allRoomsRow: some View {
        Button {
            clearTargets()
            withAnimation(Theme.Motion.snappy) {
                state.showsAllRooms = true
                showRoomSwitcherCard = false
            }
        } label: {
            HStack(spacing: 8) {
                Image(systemName: "square.grid.2x2")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(state.showsAllRooms ? P.landed : P.ink3)
                    .frame(width: 6)
                Text("All rooms")
                    .font(.system(size: 12, weight: state.showsAllRooms ? .semibold : .regular))
                    .foregroundStyle(P.ink)
                Spacer(minLength: 4)
                Text("\(ActiveActors.strip(from: state.actors, connectedNames: connectedActorNames).visible.count)")
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(P.ink3)
            }
            .padding(.leading, 8)
            .padding(.trailing, ScreenLookControlMetrics.height + 6)
            .frame(height: ScreenLookControlMetrics.height)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .background(
            RoundedRectangle(cornerRadius: PopoverRoomMetrics.decisionButtonRadius, style: .continuous)
                .fill(state.showsAllRooms ? P.glassHover : Color.clear)
        )
    }

    /// Hydrates an existing active room link first (zero redundant ScreenCaptureKit restart),
    /// and makes a link only if no room has one yet. Nothing is sent until the link is copied or shown. Deduped via `surfaceShare.isBusy`.
    private func ensureInviteLinkReady() {
        guard !shotStatic else { return }
        let share = state.surfaceShare
        guard !share.isBusy else { return }
        Task { @MainActor in
            await share.ensureShareLink()
        }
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
                ScreenLookTactileButton(symbol: "xmark", variant: .subtle) {
                    withAnimation(Theme.Motion.snappy) {
                        coordinatorChatExpanded = false
                    }
                }
                .accessibilityLabel("Hide room messages")
            }
            if msgs.isEmpty {
                Text("Nobody wrote anything yet.")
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
        ScreenOpener.open("screen:xdive/add-peer") {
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
        }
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

        ScreenLookTactileButton(
            title: labelText,
            variant: .subtle,
            isActive: selectedKindFilter != nil,
            isOpen: active,
            opensMenu: true,
            truncates: true
        ) {
            hoverPopoverGroup.toggleClickPin(id: "filter")
        }
        .screenLookHoverPopover(id: "filter", group: hoverPopoverGroup, arrowEdge: .top, enabled: !shotStatic, handlesTap: false) {
            ScreenOpener.open("screen:xdive/filter-popover") {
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

    /// Pinned Row 2 toolbar: `[Room · N here ⌄] [+] [Filter ⌄]` — Spacer — `[Live] [💬 N] [All]`
    @ViewBuilder
    private var roomToolbarRow: some View {
        let visible = liveAgents.visible
        HStack(spacing: ScreenLookControlMetrics.gap) {
            roomHeaderTitle

            ScreenLookTactileButton(symbol: showAddPeerLauncher ? "xmark" : "plus", variant: .subtle, isOpen: showAddPeerLauncher) {
                withAnimation(Theme.Motion.snappy) {
                    showAddPeerLauncher.toggle()
                    state.addPeerLauncherOpen = showAddPeerLauncher
                }
                if showAddPeerLauncher && state.peerCatalog == nil && state.decisionsTransport == nil && state.peerTransport == nil {
                    Task { @MainActor in
                        await state.refreshPeerCatalog()
                    }
                }
            }
            .accessibilityLabel("Add peer")
            .xdiveTooltip("Add peer to room")

            kindFilterTrigger

            AISearch(list: aiList)

            // The right-hand controls keep their full words; a long room or filter name truncates first.
            Group {
                ScreenLookTactileButton(title: "Live", symbol: "waveform", variant: .subtle, isActive: isLiveOn) {
                    if !state.pressedByAnAI() { state.setLive(!isLiveOn) }
                }
                .xdiveTooltip(Self.liveButtonTooltip(isLiveOn: isLiveOn), visibleTriggerLabel: "Live")

                if !visibleRoomMessages.isEmpty || coordinatorChatExpanded {
                    ScreenLookTactileButton(
                        title: visibleRoomMessages.isEmpty ? nil : "\(visibleRoomMessages.count)",
                        symbol: "bubble.left.and.bubble.right",
                        variant: .subtle,
                        isOpen: coordinatorChatExpanded
                    ) {
                        withAnimation(Theme.Motion.snappy) {
                            coordinatorChatExpanded.toggle()
                        }
                    }
                    .accessibilityLabel(coordinatorChatExpanded ? "Hide room messages" : "Show room messages")
                    .xdiveTooltip("Room messages")
                }

                if !visible.isEmpty {
                    ScreenLookTactileButton(title: "All", variant: .subtle, isActive: state.whoHears == .everybody) { clearTargets() }
                        .accessibilityLabel("Everybody hears you")
                }
            }
            .fixedSize(horizontal: true, vertical: false)
        }
    }

    @ViewBuilder
    private var equalPeerRoomMiddleContent: some View {
        let filtered = RoomKindFilter.filter(liveAgents.visible, selectedKind: selectedKindFilter)
        let visible = RoomKindFilter.orderedForVoiceMode(filtered, mode: state.voiceCaptureMode)
        let pendingActorKeys = Set(state.pendingDecisions.flatMap { decision in
            [decision.madeBy, decision.workerID]
                .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
                .filter { !$0.isEmpty }
        })

        let waiting = Set(visible.filter { pendingActorKeys.contains($0.id.lowercased()) || pendingActorKeys.contains($0.name.lowercased()) }.map(\.id))
        let place: AIList.Place = state.showsAllRooms ? .allRooms : .room(state.activeRoomID)

        // One tile layout for any number of peers, so what tests render is what people see.
        let attentionActorID = (state.hasPendingApproval ? activeTaskActor?.id : nil)
            ?? visible.first { pendingActorKeys.contains($0.id.lowercased()) || pendingActorKeys.contains($0.name.lowercased()) }?.id

        VStack(alignment: .leading, spacing: 6) {
            if showRoomSwitcherCard {
                ScreenOpener.open("screen:xdive/room-switcher") { roomSwitcherCard }
            }

            if showAddPeerLauncher {
                addPeerLauncherPanel
            }

            if coordinatorChatExpanded {
                ScreenOpener.open("screen:xdive/room-messages") { roomMessagesFeedSection }
            }

            if visible.isEmpty {
                // It is there for them, so without them it says how they come.
                if liveAgents.visible.isEmpty, !showAddPeerLauncher, state.letsAIsIn {
                    BringInRow(state: state, title: "Bring in your AI")
                        .glassControlFace(cornerRadius: PopoverRoomMetrics.cardRadius)
                        .modifier(ScreenMark(corner: PopoverRoomMetrics.cardRadius))
                }
            } else {
                TeammatesView(
                    actors: visible,
                    list: aiList,
                    needing: waiting,
                    questions: questions,
                    rooms: roomsByID,
                    isFiltered: selectedKindFilter != nil,
                    width: activeWidth - 32,
                    onAnswer: { decision, choice in
                        Task { @MainActor in await state.respondToDecision(id: decision.id, choice: choice) }
                    },
                    onGoToRoom: { room in
                        clearTargets()
                        withAnimation(Theme.Motion.snappy) { state.goToRoom(room.id) }
                    },
                    connectedNames: connectedActorNames,
                    attentionActorID: attentionActorID,
                    focusedActorID: $focusedActorID,
                    targetedActorIDs: $targetedActorIDs,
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
                        pressed?.cancel()
                        loadInstalledHarnesses(for: actor)
                        openPrimaryHarness(for: actor)
                    },
                    onRequestMessage: { actor in
                        pressed?.cancel()
                        focusChatHere(for: actor)
                    },
                    onSelectTargets: { nextTargets in
                        syncTargetedActorsToBrain(nextTargets)
                        talk(with: nextTargets, pressedAFace: aiList.picked.count == 1)
                    },
                    onFollow: { syncTargetedActorsToBrain($0) },
                    onViewSurface: AIDesktops.areOn ? { actor in
                        openSurfaceViewer([actor])
                    } : nil,
                    // Read when it is asked for: a tile that wasn't built again still has the menu it was built with.
                    onViewAllSurfaces: AIDesktops.areOn ? {
                        let shown = RoomKindFilter.filter(liveAgents.visible, selectedKind: selectedKindFilter)
                        openSurfaceViewer(RoomKindFilter.orderedForVoiceMode(shown, mode: state.voiceCaptureMode))
                    } : nil,
                    onDropNote: { actor in
                        quickDropText = ""
                        dropTargetActor = actor
                    }
                )
            }

            if state.voiceCaptureMode == .liveDuplex && !hasStreamingVoicePeer && !visible.isEmpty {
                HStack(spacing: 5) {
                    Circle()
                        .fill(P.canopy.opacity(0.75))
                        .frame(width: 5, height: 5)
                        .accessibilityHidden(true)
                    Text("None of these AIs can hear you live. Click + to add one that can.")
                        .font(.system(size: 10.5, weight: .regular))
                        .foregroundStyle(P.ink3)
                        .lineLimit(1)
                }
                .padding(.horizontal, 4)
            }
        }
        .onChange(of: place, initial: true) { _, now in aiList.go(to: now) }
        // Without anybody there is no list that would say so, and all of this is built anew.
        .onChange(of: visible.isEmpty, initial: true) { _, none in if none { aiList.know([]) } }
        .onChange(of: focusedActorID) { _, id in
            if let actor = visible.first(where: { $0.id == id }) { loadInstalledHarnesses(for: actor) }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Peers in room")
    }

    /// Named only while all of them are shown.
    private var roomsByID: [String: RoomSummary] {
        guard state.showsAllRooms else { return [:] }
        let known = Dictionary(state.rooms.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return known.isEmpty ? ["main": RoomSummary(id: "main", name: "Main")] : known
    }

    /// The AI in the list who asks this. Without one, the question has a card of its own.
    private func asker(of decision: PeerDecisionItem) -> ActorSeen? {
        let names = [decision.madeBy, decision.workerID].compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }.filter { !$0.isEmpty }
        return RoomKindFilter.filter(liveAgents.visible, selectedKind: selectedKindFilter).first { names.contains($0.id.lowercased()) || names.contains($0.name.lowercased()) }
    }

    /// What each AI asks, by its id: the first question first.
    private var questions: [String: PeerDecisionItem] {
        Dictionary(state.pendingDecisions.compactMap { decision in asker(of: decision).map { ($0.id, decision) } }, uniquingKeysWith: { first, _ in first })
    }

    private var hasStreamingVoicePeer: Bool {
        liveAgents.visible.contains { ActorCapabilities.supportsLiveStream($0) }
    }

    /// Peer-attributed inline approval card (`"<Peer> asks: <title>"`).
    private func peerDecisionCard(_ decision: PeerDecisionItem) -> some View {
        let asker = decision.peerName(matching: liveAgents.visible)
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
                    ScreenLookTactileButton(title: choice.label, variant: isPrimary ? .primary : .subtle, fillsWidth: isPrimary) {
                        Task { @MainActor in
                            await state.respondToDecision(id: decision.id, choice: choice.id)
                        }
                    }
                    .accessibilityLabel("\(choice.label): \(decision.title)")
                }

                if let proofURL = decision.proofURL {
                    ScreenLookTactileButton(title: "Proof", symbol: "arrow.up.right.square", variant: .subtle) {
                        NSWorkspace.shared.open(proofURL)
                    }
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
    /// 2. else whoever is chosen in the list
    /// 3. else broadcast `actor_steer` (`targeted_actor_ids: []`) to all live peers.
    /// Fails immediately if a targeted peer disconnected.
    /// Of several who are chosen, the service gives something `spoken` to the one it's for.
    func sendInlineChatMessage(spoken: String? = nil) {
        let text = (spoken ?? inlineChatDraft).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        let visible = liveAgents.visible
        // Read now, not when the screen was last drawn: a message never goes to more than the field says.
        let chosen = aiList.ids(among: RoomKindFilter.filter(visible, selectedKind: selectedKindFilter))
        if chosen == nil, TeammatesSelection.resolveMentionedActorIDs(in: text, actors: visible).isEmpty {
            nobodyGotIt = aiList.nobodyHears ?? "None of them is here right now."
            state.peerDispatchError = nobodyGotIt
            return
        }
        let isSpoken = state.wasDictated(text) || spoken != nil
        if spoken == nil {
            inlineChatDraft = ""
            mentionPickerForcedOpen = false
            mentionPickerSuppressed = false
            mentionHighlightedIndex = 0
        }
        let named = Self.resolveOutgoingTargetIDs(
            text: text,
            targetedActorIDs: chosen ?? [],
            visibleActors: visible
        )
        // Without a name the service means the room it is in.
        let targetIDs = named.isEmpty && state.showsAllRooms ? visible.map(\.id) : named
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
        state.recordRoomMessage(id: eventID, role: "user", text: text, partial: false, modality: isSpoken ? "voice" : "typed")
        Task { @MainActor in
            let res = await state.steerPeersWithReceipt(targetIDs: targetIDs, text: text, spoken: isSpoken)
            if !res.ok {
                if targetIDs.count == 1,
                   let sole = visible.first(where: { $0.id == targetIDs[0] }) {
                    state.peerDispatchError = "\(ActiveActors.shortName(for: sole.name)) disconnected."
                } else {
                    state.peerDispatchError = res.error ?? "Your message didn't reach any AI."
                }
            } else if res.targets.isEmpty || !res.delivered {
                state.peerDispatchError = res.error ?? "No AI is connected yet. Click + to add one."
            } else {
                let labelsByID = Dictionary(
                    uniqueKeysWithValues: visible.map { ($0.id, ActiveActors.shortName(for: $0.name)) }
                )
                let receipt = res.deliveryReceipt(requestedTargetIDs: isSpoken ? res.targets : targetIDs, labelsByID: labelsByID)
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
            // Two with the same short name are told apart by the whole one.
            let isShared = visible.contains { $0.id != actor.id && ActiveActors.shortName(for: $0.name).lowercased() == short.lowercased() }
            let displayName = short.isEmpty || isShared ? actor.name : short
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

    /// The Mac's share list stands in front of Invite. A small window that only hovers isn't in the way and goes with the main one.
    static func closeInFront(of small: ScreenLookHoverPopoverGroup) -> Bool {
        if RoomLinkShareList.closeOpen() { return true }
        guard let id = small.pinnedID else { return false }
        small.dismiss(id: id)
        return true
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
        let placeholder = talkLine ?? composerPlaceholder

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
                    if dispatchError == AppState.turnedOff {
                        Spacer(minLength: 0)
                        Button("Turn it on") { if !state.pressedByAnAI() { state.turnMicrophoneOn() } }
                            .buttonStyle(LinkButton(color: P.canopy))
                    }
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

            ScreenOpener.open("screen:xdive/chat-composer") {
                peerComposerTray(
                    placeholder: placeholder,
                    mode: mode,
                    waveActive: waveActive,
                    canSend: canSend
                )
            }
            .zIndex(2)
        }
        .onChange(of: inlineChatDraft) { oldValue, newValue in
            if oldValue.isEmpty && !newValue.isEmpty && !state.pressedByAnAI() { state.startsToWrite() }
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
                            .lineLimit(talkLine == nil ? 2 : 1)
                            .truncationMode(talkLineCut)
                            .frame(maxWidth: .infinity, minHeight: 20, alignment: .leading)
                    } else {
                        TextField(talkLine == nil ? placeholder : "", text: $inlineChatDraft, axis: .vertical)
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
                            // One line, however much you say, so nothing jumps.
                            .overlay(alignment: .leading) {
                                if let talkLine, inlineChatDraft.isEmpty {
                                    Text(talkLine)
                                        .font(.system(size: 13.5, weight: .regular))
                                        .foregroundStyle(P.ink3)
                                        .lineLimit(1)
                                        .truncationMode(talkLineCut)
                                        .allowsHitTesting(false)
                                        .accessibilityHidden(true)
                                }
                            }
                    }
                }
                .padding(.horizontal, 12)
                .padding(.top, 10)
                .padding(.bottom, 4)

                // Bottom action row INSIDE the borderless tonal Liquid Glass composer container
                HStack(spacing: ScreenLookControlMetrics.gap) {
                    if mode == .turnDictate {
                        // Lossless single-turn dictation: [ ✕ ] Cancel + fixed 28pt wave + [ ✓ ] Done + [ ↑ ] Send
                        ScreenLookTactileButton(symbol: "xmark", variant: .subtle) {
                            state.cancelTurnDictation()
                        }
                        .accessibilityLabel("Cancel dictation")
                        .xdiveTooltip("Cancel dictation without sending")

                        PopoverLiveWaveView(
                            meter: state.overlay.model.audioMeter,
                            active: true,
                            shortcutWords: state.companion.talk.words,
                            reduceMotion: reduceMotion,
                            shotStatic: shotStatic,
                            height: ScreenLookControlMetrics.height
                        ) {
                            state.finishTurnDictation(autoSend: false)
                        }
                        .frame(maxWidth: .infinity)

                        ScreenLookTactileButton(symbol: "checkmark", variant: .subtle) {
                            state.finishTurnDictation(autoSend: false)
                        }
                        .accessibilityLabel("Finish dictating into draft")
                        .xdiveTooltip("Done dictating (edit before sending)")

                        ScreenLookTactileButton(symbol: "arrow.up", variant: .primary) {
                            state.finishTurnDictation(autoSend: true)
                        }
                        .accessibilityLabel("Finish dictating and send")
                        .xdiveTooltip("Finish dictating and send")
                    } else {
                        // Idle composer: [ @ ] Mention, space, [ 🎙 ] Dictate + [ ↑ ] Send. While you talk, the wave is in the middle.
                        ScreenLookTactileButton(symbol: "at", variant: .subtle, isActive: isMentionPickerVisible) {
                            toggleMentionPickerButton()
                        }
                        .accessibilityLabel("Mention a peer")
                        .xdiveTooltip("Mention a peer (@)")

                        if mode == .turnTalk {
                            PopoverLiveWaveView(
                                meter: state.overlay.model.audioMeter,
                                active: true,
                                shortcutWords: state.companion.talk.words,
                                reduceMotion: reduceMotion,
                                shotStatic: shotStatic,
                                height: ScreenLookControlMetrics.height
                            ) {
                                state.setLive(false)
                            }
                            .frame(maxWidth: .infinity)
                        } else {
                            Spacer(minLength: 6)

                            ScreenLookTactileButton(symbol: "mic.fill", variant: .subtle) {
                                if !state.pressedByAnAI() { state.startTurnDictation() }
                            }
                            .accessibilityLabel("Dictate message")
                            .xdiveTooltip("Dictate a single message (won't send until Done or Send)")
                        }

                        ScreenLookTactileButton(symbol: "arrow.up", variant: canSend ? .primary : .subtle) {
                            sendInlineChatMessage()
                        }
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
            .modifier(ScreenMark(corner: trayRadius))
        }
    }

    /// Of your own words the newest count, of everything else the beginning.
    private var talkLineCut: Text.TruncationMode {
        state.voiceCaptureMode == .turnTalk && !state.liveVoicePartialText.isEmpty ? .head : .tail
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
        .glassControlFace(cornerRadius: Theme.Radius.card)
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
                ScreenLookTactileButton(title: offer.title, variant: .primary) { if !state.acceptModelOffer() { openSettings() } }
                if offer.provider != nil {
                    Button("Other models") { openSettings() }.buttonStyle(LinkButton())
                }
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .glassControlFace(cornerRadius: Theme.Radius.card)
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

    /// The macOS privacy page a problem points at, named the way System Settings names it.
    static func permissionPrompt(for text: String) -> (label: String, pane: String)? {
        let lower = text.lowercased()
        if lower.contains("screen recording") { return ("Screen Recording off", "Privacy_ScreenCapture") }
        if lower.contains("accessibility") || lower.contains("protection override") {
            return ("\(ControlPermission.name()) off", "Privacy_Accessibility")
        }
        if lower.contains("microphone is off") || lower.contains("microphone is blocked") {
            return ("Microphone off", "Privacy_Microphone")
        }
        if lower.contains("camera access") || lower.contains("camera is off") || lower.contains("camera is blocked") {
            return ("Camera off", "Privacy_Camera")
        }
        return nil
    }

    func problemCard(_ text: String) -> some View {
        Group {
            if let perm = Self.permissionPrompt(for: text) {
                HStack(spacing: 8) {
                    Image(systemName: "lock.shield")
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(P.cutaway)
                    Text(perm.label)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(P.ink)
                        .lineLimit(1)
                    Spacer(minLength: 6)
                    ScreenLookTactileButton(title: "Open Settings", variant: .subtle) {
                        PermissionsModel.open(perm.pane)
                    }
                    ScreenLookTactileButton(symbol: "xmark", variant: .subtle) {
                        state.answer = nil
                    }
                    .iconTooltip("Dismiss")
                }
                .padding(.horizontal, 11)
                .padding(.vertical, 8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .glassControlFace(cornerRadius: Theme.Radius.card)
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
                        ScreenLookTactileButton(symbol: "xmark", variant: .subtle) {
                            state.answer = nil
                        }
                        .iconTooltip("Dismiss")
                    }
                }
                .padding(11)
                .frame(maxWidth: .infinity, alignment: .leading)
                .glassControlFace(cornerRadius: Theme.Radius.card)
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

    /// The face of each of these, by row.
    static func distinctAvatarKeys(for actors: [ActorSeen]) -> [String: String] { AvatarStyleStore.shared.faces(of: actors) }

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
        let asks = state.overlay.model.confirm

        let primaryHeadline: String = {
            if needsApproval, let summary = pendingSummary, !summary.isEmpty {
                return summary.hasSuffix("?") || summary.hasSuffix(".") ? summary : "\(summary)?"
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
                        Text("\(countdownSecs) s left")
                            .font(.system(size: 11.5, weight: .semibold).monospacedDigit())
                            .foregroundStyle(P.hold)
                            .fixedSize()
                    } else {
                        Text(elapsed(t.duration))
                            .font(T.mono.monospacedDigit())
                            .foregroundStyle(P.ink3)
                            .fixedSize()
                        ScreenLookTactileButton(title: "Stop", variant: .subtle) { state.stop() }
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
                            .lineLimit(asks == nil ? 1 : 3)
                        if let quietSubtitle {
                            Text(quietSubtitle)
                                .font(.system(size: 12, weight: .regular))
                                .foregroundStyle(P.ink2)
                                .lineLimit(1)
                        }
                    }

                    Spacer(minLength: 6)

                    if !t.steps.isEmpty {
                        ScreenLookTactileButton(
                            title: "\(t.steps.count) \(t.steps.count == 1 ? "step" : "steps")",
                            variant: .subtle,
                            isOpen: stepsExpanded,
                            opensMenu: true
                        ) {
                            withAnimation(.easeOut(duration: 0.18)) {
                                stepsExpanded.toggle()
                            }
                        }
                        .accessibilityLabel(stepsExpanded ? "Hide \(t.steps.count) steps" : "Show \(t.steps.count) steps")
                        .accessibilityValue(stepsExpanded ? "Expanded" : "Collapsed")
                        .xdiveTooltip(stepsExpanded ? "Hide step trace" : "Inspect \(t.steps.count) steps")
                    }
                }
                .padding(.top, 12)
                if let exactly = asks?.exactly { WordForWord(exactly).padding(.top, 8) }

                // Spacious, zero-duplication action row: pure "Allow" beside subtle "Stop".
                if needsApproval {
                    HStack(spacing: 8) {
                        ScreenLookTactileButton(title: "Allow", symbol: "checkmark", variant: .primary, fillsWidth: true) { allow(asks?.id) }
                        .accessibilityLabel("Allow")
                        .xdiveTooltip("Allow this. It is canceled in \(countdownSecs) s if you do nothing", visibleTriggerLabel: "Allow")

                        ScreenLookTactileButton(title: "Stop", variant: .subtle) { state.stop() }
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

    /// A press counts for the question that stood there, and for no other that has taken its place meanwhile.
    private func allow(_ asked: String?) {
        if state.overlay.model.confirm?.id == asked { state.approvePendingAction(source: .click) }
    }

    @ViewBuilder
    func stepRow(_ s: Step, time: Double, countdownSecs: Int, hasNext: Bool) -> some View {
        let asked = state.overlay.model.confirm?.id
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
                allow(asked)
            } label: {
                content
                    .padding(.horizontal, 6)
                    .background(
                        RoundedRectangle(cornerRadius: Theme.Radius.chip, style: .continuous)
                            .fill(P.hold.opacity(0.08))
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

    // MARK: - Single Calm Footer Row (teammate chips on left + Live button on right)

    /// Clean plain human tooltip copy for the `Live` footer toggle (never exposes raw internal engine strings).
    static func liveButtonTooltip(isLiveOn: Bool) -> String {
        isLiveOn ? "Live is on. Click to stop." : "Talk live while xdive watches and acts"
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
        Button(action: onTap) {
            VoiceWaveView(level: meter.level, bands: meter.bands, active: active, compact: height <= 32, frozen: shotStatic)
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
struct InviteHoverPopoverView: View {
    @ObservedObject var surfaceShare: LiveSurfaceShareController
    let roomDisplayName: String
    let controlSocketPort: Int
    @Binding var inviteCopied: Bool
    @Binding var showShareQRPopover: Bool
    var onShareListOpenChanged: (Bool) -> Void = { _ in }
    @ViewState private var shareListOpen = false
    @ViewState private var shareListAnchor = NSView()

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

                ScreenLookTactileButton(symbol: inviteCopied ? "checkmark" : "doc.on.doc", variant: .subtle, tint: inviteCopied ? P.landed : nil) {
                    let textToCopy = liveLink.isEmpty ? GroupCallInvite.line(port: controlSocketPort) : liveLink
                    let pb = NSPasteboard.general
                    pb.clearContents()
                    pb.setString(textToCopy, forType: .string)
                    surfaceShare.linkHandedOut()
                    withAnimation(Theme.Motion.snappy) { inviteCopied = true }
                    Task { @MainActor in
                        try? await Task.sleep(for: .milliseconds(1500))
                        withAnimation(Theme.Motion.snappy) { inviteCopied = false }
                    }
                }
                .iconTooltip("Copy link and share your screen")

                if !liveLink.isEmpty {
                    ScreenLookTactileButton(symbol: "square.and.arrow.up", variant: .subtle, isOpen: shareListOpen) {
                        RoomLinkShareList.open(liveLink, sharing: surfaceShare, from: shareListAnchor) {
                            shareListOpen = $0
                            onShareListOpenChanged($0)
                        }
                    }
                    .background(ShareListAnchor(view: shareListAnchor))
                    .iconTooltip("Send link and share your screen")

                    ScreenLookTactileButton(symbol: "qrcode", variant: .subtle, isOpen: showShareQRPopover) {
                        showShareQRPopover.toggle()
                        surfaceShare.linkHandedOut()
                    }
                    .iconTooltip("Show QR code and share your screen")
                    .popover(isPresented: $showShareQRPopover, arrowEdge: .bottom) {
                        ScreenOpener.open("screen:xdive/share-qr-popover") { ShareQRCodePopoverContent(link: liveLink) }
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
    /// Closes what was opened from the window and stands in front of it. False when there is nothing.
    var onCloseInFront: (() -> Bool)?

    /// Escape closes one thing at a time, the front one first. False: now it's the window's turn.
    @MainActor func stepBack() -> Bool {
        if onCloseInFront?() == true { return true }
        guard isMentionPickerOpen else { return false }
        onDismissMentionPicker?()
        return true
    }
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

    @ViewState private var dynamicProgress = ChatStreamScrollEdgeProgress()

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

    @ViewState private var revealed: Bool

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
