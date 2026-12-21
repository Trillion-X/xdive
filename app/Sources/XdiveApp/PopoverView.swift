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

/// Resize edge/corner hit-target for user-resizable `PopoverPanel`.
enum PopoverResizeEdge: Equatable, Sendable {
    case left
    case right
    case bottom
    case bottomLeft
    case bottomRight

    var affectsWidth: Bool { self != .bottom }
    var affectsHeight: Bool { self == .bottom || self == .bottomLeft || self == .bottomRight }
}

/// Exact concentric corner geometry for the Coordinator card, inline chat thread,
/// composer tray, mention dropdown, decision actions, and working shimmer pill.
/// Every nested surface satisfies `R_outer - inset = R_inner` with equal corner inset (`px == py`).
enum PopoverCoordinatorMetrics {
    /// Crisp Screen Look card corner (`12pt`, matching `Theme.Radius.card` — NEVER a 16pt pill on a 34pt collapsed bar).
    static let cardRadius: CGFloat = Theme.Radius.card // 12pt
    static let chatBodyInset: CGFloat = 3
    static let composerTrayRadius: CGFloat = Theme.Radius.concentricInner(outer: cardRadius, inset: chatBodyInset) // 9pt (Theme.Radius.segment)
    static let composerRailInset: CGFloat = 3
    static let composerButtonRadius: CGFloat = Theme.Radius.concentricInner(outer: composerTrayRadius, inset: composerRailInset) // 6pt (Theme.Radius.chip)
    static let headerBadgeInset: CGFloat = 6
    static let headerBadgeRadius: CGFloat = Theme.Radius.concentricInner(outer: cardRadius, inset: headerBadgeInset) // 6pt (34pt row -> 22pt badge = 6pt vertical inset)
    static let mentionOuterRadius: CGFloat = Theme.Radius.card // 12pt
    static let mentionInset: CGFloat = 4
    static let mentionRowRadius: CGFloat = Theme.Radius.concentricInner(outer: mentionOuterRadius, inset: mentionInset) // 8pt
    static let workingPillInset: CGFloat = 4
    static let workingPillStopRadius: CGFloat = Theme.Radius.chip // 6pt
    static let workingPillRadius: CGFloat = Theme.Radius.concentricOuter(inner: workingPillStopRadius, inset: workingPillInset) // 10pt
    static let decisionInset: CGFloat = 4
    static let decisionButtonRadius: CGFloat = Theme.Radius.concentricInner(outer: cardRadius, inset: decisionInset) // 8pt (matches Live button)
}

/// Candidate item displayed inside the native Screen Look `@mention` picker above the inline popover composer.
struct InlineMentionOption: Identifiable, Equatable, Sendable {
    let id: String
    let name: String
    let avatarKey: String
    let provider: String?
    let status: ActorAvatarStatus
    let subtitle: String?
    let isCoordinator: Bool
}

/// Pure, deterministic `@mention` trigger detection, filtering, and insertion helper
/// for the inline Mac menu bar popover Coordinator Chat composer.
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

/// Menu-bar popover: ultra-calm, zero-repetition Liquid Glass command jewel.
/// Default width 360, user-resizable across `340...640` × `260...840`.
struct PopoverView: View {
    /// Default horizontal width when no custom user width is saved.
    static let fixedWidth: CGFloat = 360
    /// User-resizable width bounds (`340...640`).
    static let minWidth: CGFloat = 340
    static let maxWidth: CGFloat = 640
    /// User-resizable height bounds (`260...840`).
    static let minHeight: CGFloat = 260
    static let maxHeight: CGFloat = 840
    /// Hard compact ceiling when auto-sizing without a custom height.
    static let maxCompactHeight: CGFloat = 420
    /// Expanded ceiling when the inline Coordinator Chat drawer is open without a custom height.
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

    @ObservedObject var state: AppState
    @ObservedObject private var soundEngine: SoundFeedbackEngine = .shared
    @ObservedObject private var cursorVisibility: AgentCursorVisibilityStore = .shared
    var openSettings: () -> Void = {}
    var openGuide: () -> Void = {}
    /// The tallest the box may be on the screen it opens on (`CommandBox.maxHeight`);
    /// nil for previews and `--shot` renders.
    var maximumHeight: CGFloat?
    /// Step trace is collapsed by default so the active card reads cleanly in 0.5 seconds.
    var initialStepsExpanded: Bool = false
    /// Inline Coordinator Chat starts collapsed by default; clicking `Coordinator · Chat` toggles it in-place.
    var initialCoordinatorChatExpanded: Bool = false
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
    @ViewState private var composerStopHovered = false
    @ViewState private var composerMentionHovered = false
    @ViewState private var composerMicHovered = false
    @ViewState private var resizeGripHovered = false
    @ViewState private var focusedActorID: String?
    @ViewState private var targetedActorIDs: [String] = []
    @ViewState private var stepsHovered = false
    @ViewState private var coordinatorHovered = false
    @ViewState private var inviteCopied = false
    @ViewState private var inviteHovered = false
    @ViewState private var installedHarnesses: [InstalledHarnessItem] = []
    @ViewState private var loadingHarnesses = false
    @ViewState private var openInPresented = false
    @ViewState private var messageExpanded = false
    @ViewState private var multiMessageExpanded = false
    @ViewState private var audioMixerExpanded = false
    @ViewState private var micMuteHovered = false
    @ViewState private var speakerMixerHovered = false
    @FocusState private var inlineComposerFocused: Bool
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.popoverShotStatic) private var shotStatic

    init(
        state: AppState,
        openSettings: @escaping () -> Void = {},
        openGuide: @escaping () -> Void = {},
        maximumHeight: CGFloat? = nil,
        initialStepsExpanded: Bool = false,
        initialCoordinatorChatExpanded: Bool = false,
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
        self.openGuide = openGuide
        self.maximumHeight = maximumHeight
        self.initialStepsExpanded = initialStepsExpanded
        self.initialCoordinatorChatExpanded = initialCoordinatorChatExpanded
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
        _coordinatorChatExpanded = ViewState(initialValue: initialCoordinatorChatExpanded)
        _inlineChatDraft = ViewState(initialValue: initialInlineChatDraft)
        _mentionPickerForcedOpen = ViewState(initialValue: initialMentionPickerOpen)
    }

    /// Active horizontal width (`340...640`, defaulting to `360` when untouched).
    var activeWidth: CGFloat {
        Self.clampedWidth(preferredWidth ?? state.popoverCustomWidth ?? Self.fixedWidth)
    }

    /// Explicit user-resized height (`260...840`, clamped to display `maximumHeight`), or `nil` for auto-size.
    var activeCustomHeight: CGFloat? {
        guard let raw = preferredHeight ?? state.popoverCustomHeight else { return nil }
        return Self.clampedHeight(raw, screenLimit: maximumHeight)
    }

    /// Effective vertical ceiling when hosted in the menu-bar popover or floating panel.
    var effectiveMaxHeight: CGFloat? {
        if let customH = activeCustomHeight {
            return customH
        }
        let ceiling = coordinatorChatExpanded ? Self.maxExpandedChatHeight : Self.maxCompactHeight
        return maximumHeight.map { min($0, ceiling) }
    }

    private var connectedActorNames: Set<String> {
        state.connectedActorNames
    }

    private var liveAgents: ActiveActors.Strip {
        ActiveActors.strip(from: state.actors, connectedNames: connectedActorNames)
    }

    private var hasConnectedLiveAgents: Bool {
        !liveAgents.visible.isEmpty || !state.connectedActorNames.isEmpty
    }

    private var hasActivity: Bool {
        (state.answerIsProblem && state.answer != nil) || state.current != nil
    }

    private var isLiveOn: Bool { state.live || state.handsFree }

    private var isActivelyEngaged: Bool {
        state.listening || isLiveOn || state.menuBarActivity.isActive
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
            openInPresented = false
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

    private func loadInstalledHarnesses(for actor: ActorSeen) {
        loadingHarnesses = true
        Task { @MainActor in
            defer { loadingHarnesses = false }
            installedHarnesses = await state.fetchInstalledHarnesses(for: actor)
        }
    }

    private func openActor(_ actor: ActorSeen, in harness: InstalledHarnessItem) {
        state.openActor(actor, in: harness)
    }

    private func sendMessage(to actor: ActorSeen, text: String) async -> Bool {
        await state.steerActor(actor, text: text)
    }

    private func leaveCall(for actor: ActorSeen) {
        let nextTargets = targetedActorIDs.filter { $0 != actor.id }
        withAnimation(Theme.Motion.snappy) {
            targetedActorIDs = nextTargets
            focusedActorID = (nextTargets.count == 1) ? nextTargets.first : nil
            openInPresented = false
            messageExpanded = false
            multiMessageExpanded = false
        }
        syncTargetedActorsToBrain(nextTargets)
        state.leaveCall(for: actor)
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

        let cardBody = ZStack(alignment: .top) {
            popoverGlassBacking

            // Continuous optical prism refraction flowing smoothly from the triangle
            // tip (y = 0) down through the header and softly fading to 0 around y = 140pt.
            // Never clipped internally — the outer PopoverBubbleShape is the single clip.
            prismaticEdgeRefraction(width: width)
                .frame(width: width)
                .allowsHitTesting(false)
                .accessibilityHidden(true)

            if !shotStatic && onHeaderDragChanged != nil {
                PopoverDragHandle(
                    isFloating: isFloating,
                    onDragChanged: onHeaderDragChanged,
                    onDragEnded: onHeaderDragEnded
                )
                .frame(width: width, height: activeArrowHeight + 16)
            }

            VStack(spacing: 10) {
                header

                coordinatorSection
                    .frame(maxHeight: (customHeight != nil && coordinatorChatExpanded) ? .infinity : nil, alignment: .top)

                if let note = state.brainNote, state.status != .connected, !hasConnectedLiveAgents {
                    brainProblem(note)
                }
                if let offer = state.modelOffer, !hasConnectedLiveAgents {
                    modelOffer(offer)
                }

                if !coordinatorChatExpanded {
                    VStack(spacing: 2) {
                        if (state.listening || isLiveOn) && !state.liveVoicePartialText.isEmpty {
                            VoiceWavelengthEmanationStrip(
                                text: state.liveVoicePartialText,
                                reduceMotion: reduceMotion || shotStatic
                            )
                            .transition(.opacity)
                        }
                        askField
                    }
                    .clipped()
                }

                if let note = state.talkMovedNote ?? state.shortcutNote {
                    shortcutNotice(note, dismissable: state.talkMovedNote != nil)
                }
                if let note = state.updateNote {
                    updateNotice(note)
                }

                if hasActivity {
                    if effectiveMaxHeight != nil {
                        ScrollView {
                            activity
                                .onGeometryChange(for: CGFloat.self, of: { $0.size.height }) { activityHeight = $0 }
                        }
                        .frame(idealHeight: activityHeight, maxHeight: activityHeight)
                        .scrollBounceBehavior(.basedOnSize)
                    } else {
                        activity
                    }
                }

                footer
            }
            .padding(.top, activeArrowHeight + 16)
            .padding(.horizontal, 16)
            .padding(.bottom, 16)
            .frame(width: width)
            .frame(height: (customHeight != nil && coordinatorChatExpanded) ? customHeight : nil, alignment: .top)
        }

        Group {
            if let customHeight, coordinatorChatExpanded {
                cardBody
                    .frame(width: width, height: customHeight, alignment: .top)
            } else {
                cardBody
                    .frame(width: width)
                    .frame(maxHeight: effectiveMaxHeight)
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
        .overlay(alignment: .bottomTrailing) {
            if onResizeChanged != nil || customHeight != nil || width != Self.fixedWidth {
                PopoverResizeCornerGlyph(hovered: resizeGripHovered)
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
            state.setCoordinatorChatExpanded(coordinatorChatExpanded)
        }
        .onChange(of: isMentionPickerVisible) { _, open in
            onMentionPickerOpenChanged?(open)
        }
        .onChange(of: coordinatorChatExpanded) { _, expanded in
            state.setCoordinatorChatExpanded(expanded)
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
        return HStack(spacing: 5) {
            HStack(spacing: 5) {
                XdiveMark(size: 20)
                Text("xdive")
                    .font(.system(size: 14, weight: .semibold))
                    .tracking(-0.3)
                    .foregroundStyle(P.ink)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
            }
            .fixedSize(horizontal: true, vertical: false)
            .frame(minHeight: 24)
            .overlay {
                if !shotStatic && onHeaderDragChanged != nil {
                    PopoverDragHandle(
                        isFloating: isFloating,
                        onDragChanged: onHeaderDragChanged,
                        onDragEnded: onHeaderDragEnded
                    )
                }
            }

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
                .frame(minWidth: 2, maxWidth: .infinity, minHeight: 24, maxHeight: 24)
                .overlay {
                    if !shotStatic && onHeaderDragChanged != nil {
                        PopoverDragHandle(
                            isFloating: isFloating,
                            onDragChanged: onHeaderDragChanged,
                            onDragEnded: onHeaderDragEnded
                        )
                    }
                }

            Button(action: copyInviteAndAttach) {
                HStack(spacing: 3.5) {
                    Image(systemName: inviteCopied ? "checkmark" : "plus")
                        .font(.system(size: 9.5, weight: .semibold))
                    Text(inviteCopied ? "Copied" : "Invite")
                        .font(.system(size: 11, weight: .medium))
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                }
                .foregroundStyle(inviteCopied ? P.landed : (inviteHovered ? P.ink : P.ink2))
                .padding(.horizontal, 7)
                .frame(height: 24)
                .background(
                    RoundedRectangle(cornerRadius: Theme.Radius.chip, style: .continuous)
                        .fill(inviteCopied ? P.landedSoft : (inviteHovered ? P.glassHover : Color.clear))
                )
                .contentShape(RoundedRectangle(cornerRadius: Theme.Radius.chip, style: .continuous))
            }
            .buttonStyle(TactilePressStyle())
            .fixedSize(horizontal: true, vertical: false)
            .onHover { inviteHovered = $0 }
            .xdiveTooltip(
                "Invite someone to your screen",
                visibleTriggerLabel: inviteCopied ? "Copied" : "Invite"
            )
            .accessibilityLabel(inviteCopied ? "Copied invite" : "Invite someone to your screen")

            HStack(spacing: 1) {
                if !showProblem {
                    PartyPresencePill(controller: state.partyPresence, compactIconOnly: true)
                }
                if !liveAgents.visible.isEmpty {
                    CompactHeaderIconButton(
                        icon: "square.grid.2x2",
                        tooltip: targetedActors.isEmpty ? "View all live actor surfaces" : "View \(targetedActors.count) selected actor surfaces"
                    ) {
                        openSurfaceViewer(targetedActors.isEmpty ? liveAgents.visible : targetedActors)
                    }
                }
                CompactHeaderIconButton(
                    icon: cursorVisibility.showAllCursors ? "eye" : "eye.slash",
                    tooltip: Self.allCursorsTooltip(showAll: cursorVisibility.showAllCursors),
                    mutedAlert: !cursorVisibility.showAllCursors
                ) {
                    cursorVisibility.toggleShowAllCursors()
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
                CompactHeaderIconButton(icon: "power", tooltip: "Quit xdive", shortcut: "⌘Q", destructive: true) {
                    NSApp.terminate(nil)
                }
            }
            .fixedSize(horizontal: true, vertical: false)
        }
        .contentShape(Rectangle())
    }

    // MARK: - Front-and-Center Coordinator Entry + Inline 1-Click Decision Card (L083)

    private var coordinatorAvatarKey: String {
        if let actor = state.coordinatorActor {
            let map = Self.distinctAvatarKeys(for: liveAgents.visible)
            return map[actor.id] ?? Self.avatarIdentityKey(for: actor)
        }
        return state.coordinatorDisplayName
    }

    var coordinatorSection: some View {
        let pendingCount = state.pendingDecisions.count
        let hasPending = pendingCount > 0
        let topDecision = state.pendingDecisions.first
        let coordinatorName = state.coordinatorDisplayName
        let showRoleSuffix = coordinatorName.caseInsensitiveCompare(CoordinatorIdentity.defaultName) != .orderedSame
        let workingState = state.coordinatorWorkingState
        let coordinatorAvatarStatus: ActorAvatarStatus = {
            if state.coordinatorActor?.speaking ?? false { return .speaking }
            if workingState.isActive { return .working }
            return .idle
        }()

        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 4) {
                Button {
                    withAnimation(Theme.Motion.snappy) {
                        coordinatorChatExpanded.toggle()
                    }
                    if coordinatorChatExpanded {
                        Task { @MainActor in
                            async let msgs: () = state.refreshCoordinatorMessages()
                            async let turns: () = state.refreshActiveCoordinatorTurns()
                            _ = await (msgs, turns)
                        }
                    }
                } label: {
                    HStack(spacing: 8) {
                        ActorIdentityStack(
                            actorId: coordinatorAvatarKey,
                            size: 22,
                            status: coordinatorAvatarStatus,
                            speechLevel: 0,
                            provider: state.resolvedCoordinatorProvider
                        )

                        HStack(spacing: 4) {
                            Text(coordinatorName)
                                .font(.system(size: 12.5, weight: .semibold))
                                .foregroundStyle(P.ink)
                                .lineLimit(1)
                                .fixedSize(horizontal: true, vertical: false)
                            if showRoleSuffix && !workingState.isActive {
                                Text("· Coordinator")
                                    .font(.system(size: 11.5, weight: .medium))
                                    .foregroundStyle(P.ink3)
                                    .lineLimit(1)
                                    .fixedSize(horizontal: true, vertical: false)
                            }
                        }
                        .layoutPriority(1)
                        .fixedSize(horizontal: true, vertical: false)

                        if workingState.isActive && !coordinatorChatExpanded {
                            CoordinatorHeaderWorkingBadge(
                                label: workingState.displayLabel,
                                startedAt: workingState.startedAt ?? Date(),
                                reduceMotion: reduceMotion || shotStatic
                            )
                            .layoutPriority(0)
                            .frame(maxWidth: 165, alignment: .leading)
                        } else if case .timedOut = workingState, !coordinatorChatExpanded {
                            HStack(spacing: 4) {
                                Circle()
                                    .fill(P.cutaway)
                                    .frame(width: 5, height: 5)
                                Text("No reply")
                                    .font(.system(size: 10.5, weight: .medium))
                                    .foregroundStyle(P.cutaway)
                                    .lineLimit(1)
                            }
                            .padding(.horizontal, 7)
                            .frame(height: 22)
                            .background(
                                RoundedRectangle(cornerRadius: PopoverCoordinatorMetrics.headerBadgeRadius, style: .continuous)
                                    .fill(P.cutaway.opacity(colorScheme == .dark ? 0.16 : 0.10))
                            )
                            .fixedSize(horizontal: true, vertical: false)
                        } else if !coordinatorChatExpanded && state.silentAckActive {
                            HStack(spacing: 3.5) {
                                Image(systemName: "checkmark")
                                    .font(.system(size: 8.5, weight: .semibold))
                                    .foregroundStyle(P.ink3)
                                    .accessibilityHidden(true)
                                Text("Heard · staying quiet")
                                    .font(.system(size: 10.5, weight: .medium))
                                    .foregroundStyle(P.ink2)
                                    .lineLimit(1)
                            }
                            .padding(.horizontal, 7)
                            .frame(height: 22)
                            .background(
                                RoundedRectangle(cornerRadius: PopoverCoordinatorMetrics.headerBadgeRadius, style: .continuous)
                                    .fill(colorScheme == .dark ? Color.white.opacity(0.07) : Color.black.opacity(0.045))
                            )
                            .fixedSize(horizontal: true, vertical: false)
                            .transition(.opacity)
                            .accessibilityElement(children: .combine)
                            .accessibilityLabel("Heard, staying quiet")
                        } else if !coordinatorChatExpanded && (state.heardVoiceActive || state.activeSpeakerVerified) {
                            let speakerShort = state.activeSpeakerName?
                                .trimmingCharacters(in: .whitespacesAndNewlines)
                                .split(separator: " ")
                                .first
                                .map(String.init)
                            HStack(spacing: 4) {
                                Circle()
                                    .fill(state.activeSpeakerVerified ? P.landed : P.canopy)
                                    .frame(width: 5, height: 5)
                                    .accessibilityHidden(true)
                                Image(systemName: state.heardVoiceActive ? "waveform" : "checkmark.seal.fill")
                                    .font(.system(size: 9, weight: .semibold))
                                    .foregroundStyle(state.activeSpeakerVerified ? P.landed : P.ink2)
                                    .accessibilityHidden(true)
                                Text(state.heardVoiceActive
                                     ? "Heard"
                                     : (speakerShort ?? "Verified"))
                                    .font(.system(size: 10.5, weight: .medium))
                                    .foregroundStyle(P.ink2)
                                    .lineLimit(1)
                            }
                            .padding(.horizontal, 7)
                            .frame(height: 22)
                            .background(
                                RoundedRectangle(cornerRadius: PopoverCoordinatorMetrics.headerBadgeRadius, style: .continuous)
                                    .fill(state.activeSpeakerVerified
                                          ? P.landedSoft
                                          : (colorScheme == .dark ? Color.white.opacity(0.08) : Color.black.opacity(0.055)))
                            )
                            .fixedSize(horizontal: true, vertical: false)
                            .accessibilityElement(children: .ignore)
                            .accessibilityLabel(state.activeSpeakerVerified
                                                ? "Verified speaker: \(state.activeSpeakerName ?? "Owner")"
                                                : "Voice heard")
                        }

                        Spacer(minLength: 6)

                        Text(coordinatorChatExpanded ? "Hide" : "Chat")
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(coordinatorHovered ? P.ink : P.ink2)
                            .fixedSize()

                        Image(systemName: coordinatorChatExpanded ? "chevron.down" : "chevron.right")
                            .font(.system(size: 9.5, weight: .semibold))
                            .foregroundStyle(coordinatorHovered ? P.ink : P.ink3)
                    }
                    .padding(.leading, 10)
                    .padding(.trailing, 10)
                    .frame(maxWidth: .infinity)
                    .frame(height: 34)
                    .contentShape(Rectangle())
                }
                .buttonStyle(TactilePressStyle())
                .onHover { coordinatorHovered = $0 }
                .accessibilityLabel(coordinatorChatExpanded ? "Collapse \(coordinatorName) chat" : "\(coordinatorName). Expand inline chat")
                .accessibilityValue(workingState.isActive ? workingState.displayLabel : (coordinatorChatExpanded ? "Expanded" : "Collapsed"))
                .xdiveTooltip(coordinatorChatExpanded ? "Collapse inline chat" : "Chat with \(coordinatorName) right here")
            }

            if coordinatorChatExpanded {
                VStack(alignment: .leading, spacing: 0) {
                    if state.coordinatorMessages.isEmpty && state.coordinatorWorkingState == .idle {
                        Rectangle()
                            .fill(P.hairline)
                            .frame(height: 0.5)
                            .padding(.horizontal, 10)
                    }

                    inlineCoordinatorChatBody(coordinatorName: coordinatorName)
                }
                .clipped()
                .transition(.opacity)
            }

            if let decision = topDecision {
                Rectangle()
                    .fill(P.hairline)
                    .frame(height: 0.5)
                    .padding(.horizontal, 10)

                VStack(alignment: .leading, spacing: 8) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(decision.title)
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
                        let actions = decision.quickActions
                        let decisionRadius = PopoverCoordinatorMetrics.decisionButtonRadius
                        ForEach(Array(actions.enumerated()), id: \.element.id) { index, choice in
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
                                        if isPrimary {
                                            TactileButtonFace(primary: true, pressed: false, cornerRadius: decisionRadius)
                                        } else {
                                            TactileButtonFace(primary: false, pressed: false, cornerRadius: decisionRadius)
                                        }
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
                .padding(PopoverCoordinatorMetrics.decisionInset)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .clipShape(RoundedRectangle(cornerRadius: PopoverCoordinatorMetrics.cardRadius, style: .continuous))
        .glassControlFace(
            elevated: hasPending || coordinatorChatExpanded,
            hovered: !hasPending && !coordinatorChatExpanded && coordinatorHovered,
            cornerRadius: PopoverCoordinatorMetrics.cardRadius
        )
        .clipShape(RoundedRectangle(cornerRadius: PopoverCoordinatorMetrics.cardRadius, style: .continuous))
        .animation(Theme.Motion.snappy, value: state.pendingDecisions)
    }

    private func sendInlineChatMessage(_ raw: String? = nil) {
        let text = (raw ?? inlineChatDraft).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        if raw == nil {
            inlineChatDraft = ""
            mentionPickerForcedOpen = false
            mentionPickerSuppressed = false
            mentionHighlightedIndex = 0
        }
        state.ask(text)
    }

    /// All live actors (plus Coordinator) formatted as `@mention` candidates with overlapping Avatar + AI Model icons.
    var mentionCandidates: [InlineMentionOption] {
        let visible = liveAgents.visible
        let avatarMap = Self.distinctAvatarKeys(for: visible)
        var options: [InlineMentionOption] = []
        var seenNames = Set<String>()

        let coordName = state.coordinatorDisplayName
        let coordKey = coordName.lowercased()
        let coordProvider = state.resolvedCoordinatorProvider
        let coordSubtitle: String = {
            if coordName.caseInsensitiveCompare(CoordinatorIdentity.defaultName) != .orderedSame {
                return "Coordinator"
            }
            if let p = coordProvider?.trimmingCharacters(in: .whitespacesAndNewlines), !p.isEmpty {
                return p.prefix(1).uppercased() + p.dropFirst()
            }
            return "Ready"
        }()
        seenNames.insert(coordKey)
        options.append(
            InlineMentionOption(
                id: "mention:coordinator",
                name: coordName,
                avatarKey: coordinatorAvatarKey,
                provider: coordProvider,
                status: (state.coordinatorActor?.speaking ?? false) ? .speaking : .idle,
                subtitle: coordSubtitle,
                isCoordinator: true
            )
        )

        for actor in visible {
            let short = ActiveActors.shortName(for: actor.name).trimmingCharacters(in: .whitespacesAndNewlines)
            let displayName = short.isEmpty ? actor.name : short
            let key = displayName.lowercased()
            guard !displayName.isEmpty, !seenNames.contains(key) else { continue }
            seenNames.insert(key)
            let work = actor.working_on?.trimmingCharacters(in: .whitespacesAndNewlines)
            let subtitle: String? = {
                if let work, !work.isEmpty { return work }
                return ActiveActors.isOnCall(actor) ? "On the call" : "Ready"
            }()
            options.append(
                InlineMentionOption(
                    id: "mention:\(actor.id)",
                    name: displayName,
                    avatarKey: avatarMap[actor.id] ?? Self.avatarIdentityKey(for: actor),
                    provider: ActiveActors.provider(for: actor, fallback: nil),
                    status: ActiveActors.status(for: actor),
                    subtitle: subtitle,
                    isCoordinator: false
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
        guard coordinatorChatExpanded, !mentionPickerSuppressed else { return false }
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
    private func inlineCoordinatorChatBody(coordinatorName: String) -> some View {
        let isActiveMic = state.listening || isLiveOn
        let speaker = speakingActor
        let waveActive = isActiveMic || speaker != nil
        let canSend = !inlineChatDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let placeholder = "Message \(coordinatorName) or @mention..."
        let isCustomHeight = activeCustomHeight != nil

        VStack(alignment: .leading, spacing: 6) {
            if state.coordinatorMessages.isEmpty && state.coordinatorWorkingState == .idle {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Ask \(coordinatorName) anything, or speak hands-free.")
                        .font(.system(size: 11.5, weight: .regular))
                        .foregroundStyle(P.ink3)
                        .fixedSize(horizontal: false, vertical: true)
                    HStack(spacing: 6) {
                        ForEach(["Status check", "Pending calls"], id: \.self) { prompt in
                            Button {
                                sendInlineChatMessage(
                                    prompt == "Status check"
                                        ? "What's running across connected agents right now?"
                                        : "Summarize any pending decisions or blockers."
                                )
                            } label: {
                                Text(prompt)
                                    .font(.system(size: 11, weight: .medium))
                                    .foregroundStyle(P.ink2)
                                    .padding(.horizontal, 9)
                                    .frame(height: 24)
                                    .background(
                                        BorderlessTonalGlassWell(cornerRadius: Theme.Radius.button, lifted: true)
                                    )
                                    .contentShape(RoundedRectangle(cornerRadius: Theme.Radius.button, style: .continuous))
                            }
                            .buttonStyle(TactilePressStyle())
                        }
                    }
                }
                .padding(.horizontal, 6)
                .padding(.top, 4)
                if isCustomHeight {
                    Spacer(minLength: 0)
                }
            } else {
                let visibleMessages = Array(state.coordinatorMessages.suffix(20))
                let workingState = state.coordinatorWorkingState
                let workingAnchorID = "coordinator-working-pill"
                let bubbleRadius = PopoverCoordinatorMetrics.composerTrayRadius
                let messageList = VStack(alignment: .leading, spacing: 7) {
                    ForEach(visibleMessages) { msg in
                        HStack(alignment: .top, spacing: 6) {
                            if msg.isUser {
                                Spacer(minLength: 28)
                                VStack(alignment: .trailing, spacing: 2) {
                                    HStack(alignment: .firstTextBaseline, spacing: 5) {
                                        if msg.modality == "voice" {
                                            Image(systemName: "waveform")
                                                .font(.system(size: 9.5, weight: .semibold))
                                                .foregroundStyle(msg.speakerVerified ? P.landed.opacity(0.85) : P.ink3)
                                                .accessibilityHidden(true)
                                        }
                                        if msg.partial && msg.modality == "voice" {
                                            FluidBlurStreamingText(
                                                text: msg.text,
                                                isStreaming: true,
                                                fontSize: 12.5,
                                                textColor: P.ink,
                                                reduceMotion: reduceMotion || shotStatic
                                            )
                                        } else {
                                            Text(CoordinatorMarkdownText.attributed(from: msg.partial ? "\(msg.text) …" : msg.text))
                                                .font(.system(size: 12.5, weight: .regular))
                                                .foregroundStyle(P.ink)
                                                .fixedSize(horizontal: false, vertical: true)
                                        }
                                    }
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 7)
                                    .background(
                                        BorderlessTonalGlassWell(cornerRadius: bubbleRadius, lifted: true)
                                    )
                                    .textSelection(.enabled)
                                    .accessibilityElement(children: .combine)
                                    .accessibilityLabel({
                                        if msg.modality == "voice" {
                                            let who = msg.speakerName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                                            let prefix = msg.speakerVerified && !who.isEmpty ? "Voice from \(who)" : "Voice message"
                                            return "\(prefix): \(msg.text)"
                                        }
                                        return msg.text
                                    }())

                                    if msg.stayedQuiet {
                                        HStack(spacing: 3) {
                                            Image(systemName: "checkmark")
                                                .font(.system(size: 8.5, weight: .semibold))
                                                .foregroundStyle(P.ink3)
                                                .accessibilityHidden(true)
                                            Text("Heard · staying quiet")
                                                .font(.system(size: 10, weight: .medium))
                                                .foregroundStyle(P.ink3)
                                                .lineLimit(1)
                                        }
                                        .padding(.trailing, 3)
                                        .transition(.opacity)
                                        .accessibilityElement(children: .combine)
                                        .accessibilityLabel("Heard, staying quiet")
                                    }
                                }
                            } else {
                                ActorIdentityStack(
                                    actorId: coordinatorAvatarKey,
                                    size: 18,
                                    status: .idle,
                                    speechLevel: 0,
                                    provider: state.resolvedCoordinatorProvider
                                )
                                .padding(.top, 3)
                                Group {
                                    if msg.partial {
                                        FluidBlurStreamingText(
                                            text: msg.text,
                                            isStreaming: true,
                                            fontSize: 12.5,
                                            textColor: P.ink,
                                            reduceMotion: reduceMotion || shotStatic
                                        )
                                    } else {
                                        Text(CoordinatorMarkdownText.attributed(from: msg.text))
                                            .font(.system(size: 12.5, weight: .regular))
                                            .foregroundStyle(P.ink)
                                            .fixedSize(horizontal: false, vertical: true)
                                    }
                                }
                                .padding(.horizontal, 10)
                                .padding(.vertical, 7)
                                .background(
                                    BorderlessTonalGlassWell(cornerRadius: bubbleRadius, lifted: false)
                                )
                                .textSelection(.enabled)
                                Spacer(minLength: 16)
                            }
                        }
                        .id(msg.id)
                    }

                    if workingState != .idle {
                        HStack(alignment: .center, spacing: 6) {
                            ActorIdentityStack(
                                actorId: coordinatorAvatarKey,
                                size: 18,
                                status: workingState.isActive ? .working : .idle,
                                speechLevel: 0,
                                provider: state.resolvedCoordinatorProvider
                            )
                            CoordinatorThreadWorkingPill(
                                workingState: workingState,
                                reduceMotion: reduceMotion || shotStatic,
                                onStop: { state.stop() },
                                onRetry: { state.retryLastCoordinatorTurn() }
                            )
                            Spacer(minLength: 8)
                        }
                        .id(workingAnchorID)
                        .transition(.opacity.combined(with: .move(edge: .bottom)))
                    }
                }
                .padding(.horizontal, 6)
                .padding(.top, 8)
                .padding(.bottom, 6)

                if shotStatic {
                    messageList
                        .modifier(
                            ChatStreamScrollFadeModifier(
                                staticTopProgress: visibleMessages.count > 2 ? 1.0 : 0.0,
                                staticBottomProgress: 0.0
                            )
                        )
                    if isCustomHeight {
                        Spacer(minLength: 0)
                    }
                } else {
                    ScrollViewReader { proxy in
                        let scheduleSmoothScroll: (_ force: Bool) -> Void = { force in
                            guard force || isChatNearBottom else { return }
                            let target = state.coordinatorWorkingState != .idle ? workingAnchorID : state.coordinatorMessages.last?.id
                            guard let target else { return }
                            smoothScrollTask?.cancel()
                            smoothScrollTask = Task { @MainActor in
                                try? await Task.sleep(nanoseconds: 55_000_000)
                                guard !Task.isCancelled else { return }
                                if reduceMotion {
                                    proxy.scrollTo(target, anchor: .bottom)
                                } else {
                                    withAnimation(.easeOut(duration: 0.22)) {
                                        proxy.scrollTo(target, anchor: .bottom)
                                    }
                                }
                            }
                        }
                        let rawScrollView = ScrollView {
                            messageList
                                .onGeometryChange(for: CGFloat.self, of: { $0.size.height }) { h in
                                    if abs(h - chatThreadHeight) > 0.5 {
                                        chatThreadHeight = h
                                    }
                                }
                        }
                        .frame(
                            minHeight: isCustomHeight ? 72 : nil,
                            idealHeight: isCustomHeight ? nil : min(max(chatThreadHeight, 44), 156),
                            maxHeight: isCustomHeight ? .infinity : min(max(chatThreadHeight, 44), 156)
                        )
                        .scrollBounceBehavior(.basedOnSize)
                        .modifier(ChatStreamScrollFadeModifier())

                        Group {
                            if #available(macOS 15.0, *) {
                                rawScrollView.onScrollGeometryChange(for: Bool.self) { geo in
                                    let distanceFromBottom = geo.contentSize.height - (geo.contentOffset.y + geo.containerSize.height)
                                    return distanceFromBottom <= 44
                                } action: { _, nearBottom in
                                    isChatNearBottom = nearBottom
                                }
                            } else {
                                rawScrollView
                            }
                        }
                        .onAppear {
                            isChatNearBottom = true
                            let target = workingState != .idle ? workingAnchorID : visibleMessages.last?.id
                            if let target {
                                proxy.scrollTo(target, anchor: .bottom)
                            }
                        }
                        .onDisappear {
                            smoothScrollTask?.cancel()
                            smoothScrollTask = nil
                        }
                        .onChange(of: state.coordinatorMessages.count) { _, _ in
                            let lastIsUser = state.coordinatorMessages.last?.isUser == true
                            if lastIsUser { isChatNearBottom = true }
                            scheduleSmoothScroll(lastIsUser)
                        }
                        .onChange(of: state.coordinatorMessages.last?.text) { _, _ in
                            scheduleSmoothScroll(false)
                        }
                        .onChange(of: state.coordinatorWorkingState) { _, next in
                            if next != .idle {
                                scheduleSmoothScroll(false)
                            } else {
                                scheduleSmoothScroll(false)
                            }
                        }
                    }
                }
            }

            // Real HTTP/network error notice when typed Coordinator dispatch fails.
            if let dispatchError = state.coordinatorDispatchError, !dispatchError.isEmpty {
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
                    RoundedRectangle(cornerRadius: PopoverCoordinatorMetrics.composerTrayRadius, style: .continuous)
                        .fill(P.cutaway.opacity(colorScheme == .dark ? 0.14 : 0.08))
                )
            }

            // Voice Wavelength Emanation: live partial spoken words bloom softly upward right above the wavelength bar.
            if isActiveMic && !state.liveVoicePartialText.isEmpty {
                VoiceWavelengthEmanationStrip(
                    text: state.liveVoicePartialText,
                    reduceMotion: reduceMotion || shotStatic
                )
                .clipped()
                .transition(.opacity)
            }

            // Native Screen Look @mention picker directly above the rounded composer tray
            // Concentric geometry: outer card 12pt - 4pt inset = inner row 8pt.
            if isMentionPickerVisible {
                inlineMentionPickerDropdown(options: filteredMentionOptions)
                    .transition(.opacity.combined(with: .move(edge: .bottom)))
            }

            // Unified Screen Look rounded composer container:
            // - Borderless tonal Liquid Glass well (zero flat stroke borders)
            // - Real 3D tactile Liquid Glass controls matching FooterLiveButton
            // - Exact concentric ladder: 16pt card - 4pt inset = 12pt tray; 12pt tray - 4pt inset = 8pt buttons
            inlineCoordinatorComposer(
                coordinatorName: coordinatorName,
                placeholder: placeholder,
                isActiveMic: isActiveMic,
                waveActive: waveActive,
                canSend: canSend
            )
        }
        .padding(PopoverCoordinatorMetrics.chatBodyInset)
        .frame(maxHeight: isCustomHeight ? .infinity : nil, alignment: .top)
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
        let outerRadius = PopoverCoordinatorMetrics.mentionOuterRadius // 12pt
        let inset = PopoverCoordinatorMetrics.mentionInset // 4pt
        let innerRadius = PopoverCoordinatorMetrics.mentionRowRadius // 8pt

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
    private func inlineCoordinatorComposer(
        coordinatorName: String,
        placeholder: String,
        isActiveMic: Bool,
        waveActive: Bool,
        canSend: Bool
    ) -> some View {
        let trayRadius = PopoverCoordinatorMetrics.composerTrayRadius // 12pt (16pt card - 4pt inset)
        let railInset = PopoverCoordinatorMetrics.composerRailInset // 4pt equal corner inset
        let buttonRadius = PopoverCoordinatorMetrics.composerButtonRadius // 8pt (12pt tray - 4pt inset)
        let buttonSize: CGFloat = 28

        VStack(alignment: .leading, spacing: 4) {
            // Top text input row: crisp 13.5pt type, placeholder "Message Coordinator or @mention..."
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
                        .onKeyPress(.return) {
                            guard isMentionPickerVisible else { return .ignored }
                            let opts = filteredMentionOptions
                            let idx = min(max(0, mentionHighlightedIndex), max(0, opts.count - 1))
                            if idx < opts.count {
                                selectMentionOption(opts[idx])
                                return .handled
                            }
                            return .ignored
                        }
                        .accessibilityLabel(placeholder)
                }
            }
            .padding(.horizontal, 10)
            .padding(.top, 9)
            .padding(.bottom, 4)

            // Bottom action row INSIDE the borderless tonal Liquid Glass composer container
            HStack(spacing: 6) {
                if isActiveMic {
                    // Left: [ ✕ ] Cancel voice (real 3D tactile Liquid Glass face)
                    Button {
                        state.cancelDeskVoice()
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(composerCancelHovered ? P.ink : P.ink2)
                            .frame(width: buttonSize, height: buttonSize)
                            .glassControlFace(elevated: true, hovered: composerCancelHovered, cornerRadius: buttonRadius)
                    }
                    .buttonStyle(TactilePressStyle(isIcon: true))
                    .onHover { composerCancelHovered = $0 }
                    .accessibilityLabel("Cancel voice")
                    .xdiveTooltip("Cancel voice without sending")

                    // Center: Glowing Screen Look Threads wavelength prism ribbon inside the composer
                    PopoverLiveWaveView(
                        meter: state.overlay.model.audioMeter,
                        active: waveActive,
                        shortcutWords: state.companion.talk.words,
                        reduceMotion: reduceMotion,
                        shotStatic: shotStatic,
                        height: buttonSize
                    ) {
                        state.stopDeskVoice()
                    }
                    .frame(maxWidth: .infinity)

                    // Right: [ ■ ] 3D tactile destructive-red Liquid Glass Stop button
                    Button {
                        state.stopDeskVoice()
                    } label: {
                        Image(systemName: "stop.fill")
                            .font(.system(size: 9.5, weight: .bold))
                            .foregroundStyle(Color.white)
                            .frame(width: buttonSize, height: buttonSize)
                            .destructiveButtonFace(hovered: composerStopHovered, cornerRadius: buttonRadius)
                    }
                    .buttonStyle(TactilePressStyle(isIcon: true))
                    .onHover { composerStopHovered = $0 }
                    .accessibilityLabel("Stop live voice")
                    .xdiveTooltip("Stop live voice")
                } else {
                    // Left: [ @ ] Mention button (real 3D tactile Liquid Glass face)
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
                    .accessibilityLabel("Mention a teammate")
                    .xdiveTooltip("Mention an active actor (@)")

                    Spacer(minLength: 6)

                    // Right: Voice mic button (real 3D tactile Liquid Glass face) + [ ↑ ] Send button
                    Button {
                        state.startDeskHandsFreeVoice()
                    } label: {
                        Image(systemName: "mic.fill")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(composerMicHovered ? P.ink : P.ink2)
                            .frame(width: buttonSize, height: buttonSize)
                            .glassControlFace(elevated: true, hovered: composerMicHovered, cornerRadius: buttonRadius)
                    }
                    .buttonStyle(TactilePressStyle(isIcon: true))
                    .onHover { composerMicHovered = $0 }
                    .accessibilityLabel("Talk hands-free")
                    .xdiveTooltip("Talk hands-free (auto-sends when you pause)")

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
                                .transition(.move(edge: .top).combined(with: .opacity))
                        }
                    }
                    .padding(.top, 12)
                    .transition(.opacity.combined(with: .move(edge: .top)))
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
        let voiceMuted = state.voiceMuted || state.voiceVolume <= 0.001
        let sfxMuted = !soundEngine.enabled || soundEngine.packID == SoundFeedbackEngine.silentPackID || soundEngine.volume <= 0.001
        let allOutputMuted = voiceMuted && sfxMuted
        let sfxMutedBinding = Binding<Bool>(
            get: { !soundEngine.enabled || soundEngine.packID == SoundFeedbackEngine.silentPackID || soundEngine.volume <= 0.001 },
            set: { nextMuted in
                soundEngine.enabled = !nextMuted
                if !nextMuted && soundEngine.packID == SoundFeedbackEngine.silentPackID {
                    soundEngine.packID = SoundFeedbackEngine.defaultPackID
                }
            }
        )

        return VStack(alignment: .leading, spacing: 8) {
            if audioMixerExpanded {
                ScreenLookAudioMixerPanel(
                    voiceMuted: $state.voiceMuted,
                    voiceVolume: $state.voiceVolume,
                    sfxMuted: sfxMutedBinding,
                    sfxVolume: $soundEngine.volume,
                    isSpeakingNow: speakingActor != nil,
                    onSkipCurrentReply: { state.stopSpeakingNow() }
                )
                .transition(.opacity.combined(with: .move(edge: .bottom)))
            }

            HStack(spacing: 6) {
                if !liveAgents.visible.isEmpty {
                    TeammatesView(
                        actors: state.actors,
                        connectedNames: connectedActorNames,
                        attentionActorID: state.hasPendingApproval ? activeTaskActor?.id : nil,
                        focusedActorID: $focusedActorID,
                        targetedActorIDs: $targetedActorIDs,
                        showFocusedDetail: false,
                        installedHarnesses: installedHarnesses,
                        loadingHarnesses: loadingHarnesses,
                        inviteCopied: inviteCopied,
                        mutedActorIDs: state.mutedActorIDs,
                        onLoadHarnesses: { actor in loadInstalledHarnesses(for: actor) },
                        onOpenIn: { actor, harness in openActor(actor, in: harness) },
                        onSendMessage: { actor, text in await sendMessage(to: actor, text: text) },
                        onToggleMute: { actor in state.toggleMute(for: actor) },
                        onInvite: { _ in copyInviteAndAttach() },
                        onLeave: { leaveCall(for: $0) },
                        onRename: { state.promptRenameActor($0) },
                        onRequestOpenIn: { actor in
                            loadInstalledHarnesses(for: actor)
                            openInPresented = true
                        },
                        onRequestMessage: { _ in
                            withAnimation(Theme.Motion.snappy) {
                                messageExpanded = true
                            }
                        },
                        onSelectTargets: { nextTargets in
                            syncTargetedActorsToBrain(nextTargets)
                        },
                        onViewSurface: { actor in
                            openSurfaceViewer([actor])
                        },
                        onViewAllSurfaces: {
                            openSurfaceViewer(liveAgents.visible)
                        }
                    )
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .layoutPriority(0)
                } else {
                    Text("No teammates connected")
                        .font(.system(size: 11.5, weight: .regular))
                        .foregroundStyle(P.ink3)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .layoutPriority(0)
                }

                // Separate Microphone mute toggle (mutes YOUR mic only)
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
                .layoutPriority(1)

                // Separate Speaker / Audio Mixer toggle (AI Voice + Sound Effects)
                Button {
                    let next = !audioMixerExpanded
                    if next {
                        XdiveTooltipController.shared.dismiss(recordWarmTimestamp: false)
                    }
                    withAnimation(Theme.Motion.snappy) {
                        audioMixerExpanded = next
                    }
                } label: {
                    Image(systemName: allOutputMuted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(allOutputMuted ? P.cutaway : (audioMixerExpanded || speakerMixerHovered ? P.ink : P.ink2))
                        .frame(width: 28, height: 28)
                        .glassControlFace(elevated: audioMixerExpanded || allOutputMuted, hovered: speakerMixerHovered, cornerRadius: Theme.Radius.button)
                }
                .buttonStyle(TactilePressStyle())
                .onHover { speakerMixerHovered = $0 }
                .xdiveTooltip(audioMixerExpanded ? nil : Self.speakerMixerTooltip(voiceMuted: voiceMuted, sfxMuted: sfxMuted))
                .accessibilityLabel("Adjust AI voice and sound effects")
                .fixedSize()
                .layoutPriority(1)

                FooterLiveButton(
                    icon: "waveform",
                    label: isLiveOn ? "Live" : "Talk",
                    active: isLiveOn,
                    tooltip: Self.liveButtonTooltip(isLiveOn: isLiveOn)
                ) {
                    state.setLive(!isLiveOn)
                }
                .fixedSize()
                .layoutPriority(1)
            }
            .frame(maxWidth: .infinity)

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
            openInPresented = false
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
                .font(.system(size: 11, weight: isActive ? .semibold : .medium))
                .foregroundStyle(
                    mutedAlert
                        ? P.cutaway
                        : (isActive
                            ? P.canopy
                            : (destructive && hovered ? P.cutaway : (hovered ? P.ink : P.ink2)))
                )
                .frame(width: 24, height: 24)
                .background(
                    RoundedRectangle(cornerRadius: Theme.Radius.chip, style: .continuous)
                        .fill(
                            mutedAlert
                                ? P.cutaway.opacity(hovered ? 0.18 : 0.11)
                                : (isActive
                                    ? P.canopy.opacity(hovered ? 0.18 : 0.12)
                                    : (hovered ? (destructive ? P.cutaway.opacity(0.12) : P.glassHover) : Color.clear))
                        )
                )
                .contentShape(RoundedRectangle(cornerRadius: Theme.Radius.chip, style: .continuous))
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

/// Whisper-quiet diagonal micro-grip indicator in the bottom-right corner of the resizable popover.
private struct PopoverResizeCornerGlyph: View {
    let hovered: Bool

    var body: some View {
        Canvas { ctx, size in
            var path = Path()
            path.move(to: CGPoint(x: size.width - 1.5, y: size.height - 7.5))
            path.addLine(to: CGPoint(x: size.width - 7.5, y: size.height - 1.5))
            path.move(to: CGPoint(x: size.width - 1.5, y: size.height - 3.5))
            path.addLine(to: CGPoint(x: size.width - 3.5, y: size.height - 1.5))
            ctx.stroke(
                path,
                with: .color(hovered ? P.ink2.opacity(0.85) : P.ink3.opacity(0.45)),
                style: StrokeStyle(lineWidth: 1.1, lineCap: .round)
            )
        }
        .frame(width: 10, height: 10)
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

/// First-mouse AppKit drag handle placed over non-interactive header / top-strip
/// regions of `PopoverView`.
/// - When floating: initiates native WindowServer `performDrag(with:)` on the very
///   first click (even when `xdive` is not the active app) so the window glides
///   smoothly across all displays.
/// - When docked: runs an AppKit `trackEvents` loop so tearing off past the 22pt
///   threshold never cancels when SwiftUI re-renders without the top arrow caret.
final class PopoverDragHandleNSView: NSView {
    var isFloating: Bool = false
    var onDragChanged: ((CGPoint) -> Void)?
    var onDragEnded: (() -> Void)?

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override var mouseDownCanMoveWindow: Bool {
        window?.isMovableByWindowBackground ?? false
    }

    override func mouseDown(with event: NSEvent) {
        guard let window else {
            super.mouseDown(with: event)
            return
        }
        if isFloating && window.isMovable {
            window.performDrag(with: event)
            return
        }
        guard let onDragChanged else {
            super.mouseDown(with: event)
            return
        }
        let startScreenPoint = NSEvent.mouseLocation
        var started = false
        window.trackEvents(
            matching: [.leftMouseDragged, .leftMouseUp],
            timeout: NSEvent.foreverDuration,
            mode: .eventTracking
        ) { nextEvent, stop in
            guard let nextEvent else { return }
            switch nextEvent.type {
            case .leftMouseDragged:
                let current = NSEvent.mouseLocation
                if !started {
                    let dist = hypot(current.x - startScreenPoint.x, current.y - startScreenPoint.y)
                    if dist >= 3 {
                        started = true
                        onDragChanged(startScreenPoint)
                    }
                }
                if started {
                    onDragChanged(current)
                }
            case .leftMouseUp:
                if started {
                    self.onDragEnded?()
                }
                stop.pointee = true
            default:
                break
            }
        }
    }
}

private struct PopoverDragHandle: NSViewRepresentable {
    let isFloating: Bool
    let onDragChanged: ((CGPoint) -> Void)?
    let onDragEnded: (() -> Void)?

    func makeNSView(context: Context) -> PopoverDragHandleNSView {
        let v = PopoverDragHandleNSView(frame: .zero)
        v.isFloating = isFloating
        v.onDragChanged = onDragChanged
        v.onDragEnded = onDragEnded
        return v
    }

    func updateNSView(_ nsView: PopoverDragHandleNSView, context: Context) {
        nsView.isFloating = isFloating
        nsView.onDragChanged = onDragChanged
        nsView.onDragEnded = onDragEnded
    }
}

/// Host wrapper for `PopoverPanel`: relays live layout size changes back to
/// AppKit so the arrow tip stays pinned beneath the `X` menu-bar icon while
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
            .frame(maxHeight: .infinity, alignment: .top)
            .padding(.top, PopoverPlacement.shadowTop)
            .padding(.bottom, PopoverPlacement.shadowBottom)
            .padding(.horizontal, PopoverPlacement.shadowHorizontal)
    }
}

// MARK: - Live Coordinator Working / Thinking Shimmer Pills (Header + Chat Thread)

/// Subtle Screen Look animated 3-dot pulse used inside Coordinator working pills.
private struct CoordinatorPulseDots: View {
    let phase: Double
    let reduceMotion: Bool

    var body: some View {
        HStack(spacing: 2.5) {
            ForEach(0..<3, id: \.self) { idx in
                let offset = reduceMotion ? 0.65 : (0.32 + 0.68 * (0.5 + 0.5 * sin(phase * 4.2 - Double(idx) * 1.05)))
                Circle()
                    .fill(P.ink2.opacity(offset))
                    .frame(width: 4, height: 4)
            }
        }
        .accessibilityHidden(true)
    }
}

/// Subtle Screen Look shimmer sweep over active step copy (calm typography, zero neon glare).
private struct CoordinatorShimmerLabel: View {
    let text: String
    let fontSize: CGFloat
    let phase: Double
    let reduceMotion: Bool

    var body: some View {
        let base = Text(text)
            .font(.system(size: fontSize, weight: .medium))
            .lineLimit(1)
            .truncationMode(.tail)

        if reduceMotion {
            base.foregroundStyle(P.ink2)
        } else {
            let sweep = (phase * 0.65).truncatingRemainder(dividingBy: 1.0)
            let lo = max(0.0, sweep - 0.24)
            let mid = sweep
            let hi = min(1.0, sweep + 0.24)
            base
                .foregroundStyle(P.ink2)
                .overlay {
                    LinearGradient(
                        stops: [
                            .init(color: P.ink2.opacity(0.0), location: lo),
                            .init(color: P.ink.opacity(0.92), location: mid),
                            .init(color: P.ink2.opacity(0.0), location: hi),
                        ],
                        startPoint: .leading,
                        endPoint: .trailing
                    )
                    .mask(base)
                }
        }
    }
}

/// Compact live working pill displayed directly in the Coordinator header row
/// so the user immediately sees Coordinator activity even when inline chat is collapsed.
private struct CoordinatorHeaderWorkingBadge: View {
    let label: String
    let startedAt: Date
    let reduceMotion: Bool

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        TimelineView(.animation(minimumInterval: reduceMotion ? 1.0 : 1.0 / 24.0, paused: reduceMotion)) { context in
            let elapsed = max(0.0, context.date.timeIntervalSince(startedAt))
            let phase = reduceMotion ? 0.5 : context.date.timeIntervalSinceReferenceDate

            HStack(spacing: 5) {
                CoordinatorPulseDots(phase: phase, reduceMotion: reduceMotion)

                CoordinatorShimmerLabel(
                    text: label,
                    fontSize: 10.5,
                    phase: phase,
                    reduceMotion: reduceMotion
                )
                .lineLimit(1)
                .truncationMode(.tail)
                .layoutPriority(0)

                Text(String(format: "%.1fs", elapsed))
                    .font(.system(size: 10, weight: .medium).monospacedDigit())
                    .foregroundStyle(P.ink3)
                    .fixedSize()
            }
            .padding(.horizontal, 7)
            .frame(height: 22)
            .background(
                RoundedRectangle(cornerRadius: PopoverCoordinatorMetrics.headerBadgeRadius, style: .continuous)
                    .fill(colorScheme == .dark ? Color.white.opacity(0.08) : Color.black.opacity(0.055))
            )
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Coordinator working: \(label)")
    }
}

/// Live activity row rendered directly at the bottom of the Coordinator chat thread while
/// Coordinator is thinking/working — calm borderless tonal Liquid Glass shimmer row with
/// a real 3D tactile destructive-red Stop button (exact concentric 10pt -> 4pt inset -> 6pt stop).
private struct CoordinatorThreadWorkingPill: View {
    let workingState: CoordinatorWorkingState
    let reduceMotion: Bool
    let onStop: () -> Void
    let onRetry: () -> Void

    @ViewState private var stopHovered = false

    var body: some View {
        let pillRadius = PopoverCoordinatorMetrics.workingPillRadius // 10pt
        let pillInset = PopoverCoordinatorMetrics.workingPillInset // 4pt
        let controlRadius = PopoverCoordinatorMetrics.workingPillStopRadius // 6pt

        switch workingState {
        case .idle:
            EmptyView()

        case .thinking(let label, let startedAt), .working(let label, let startedAt):
            TimelineView(.animation(minimumInterval: reduceMotion ? 1.0 : 1.0 / 24.0, paused: reduceMotion)) { context in
                let elapsed = max(0.0, context.date.timeIntervalSince(startedAt))
                let phase = reduceMotion ? 0.5 : context.date.timeIntervalSinceReferenceDate

                HStack(spacing: 7) {
                    CoordinatorPulseDots(phase: phase, reduceMotion: reduceMotion)

                    CoordinatorShimmerLabel(
                        text: label,
                        fontSize: 12,
                        phase: phase,
                        reduceMotion: reduceMotion
                    )

                    Text(String(format: "%.1fs", elapsed))
                        .font(.system(size: 10.5, weight: .medium).monospacedDigit())
                        .foregroundStyle(P.ink3)
                        .fixedSize()

                    Button(action: onStop) {
                        Image(systemName: "stop.fill")
                            .font(.system(size: 7.5, weight: .bold))
                            .foregroundStyle(Color.white)
                            .frame(width: 22, height: 22)
                            .destructiveButtonFace(hovered: stopHovered, cornerRadius: controlRadius)
                    }
                    .buttonStyle(TactilePressStyle(isIcon: true))
                    .onHover { stopHovered = $0 }
                    .accessibilityLabel("Stop Coordinator")
                    .xdiveTooltip("Stop")
                }
                .padding(.leading, 10)
                .padding(.trailing, pillInset)
                .padding(.vertical, pillInset)
                .background(
                    BorderlessTonalGlassWell(cornerRadius: pillRadius, lifted: false)
                )
            }
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Coordinator status: \(label)")

        case .timedOut(let lastPrompt):
            HStack(spacing: 8) {
                Image(systemName: "exclamationmark.circle")
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(P.ink2)

                Text("No follow-up received")
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(P.ink2)
                    .lineLimit(1)

                if !lastPrompt.isEmpty {
                    Button(action: onRetry) {
                        Text("Retry")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(P.buttonPrimaryText)
                            .padding(.horizontal, 9)
                            .frame(height: 22)
                            .buttonFace(primary: true, pressed: false, cornerRadius: controlRadius)
                    }
                    .buttonStyle(TactilePressStyle())
                    .accessibilityLabel("Retry last message")
                }
            }
            .padding(.leading, 10)
            .padding(.trailing, pillInset)
            .padding(.vertical, pillInset)
            .background(
                BorderlessTonalGlassWell(cornerRadius: pillRadius, lifted: false)
            )
        }
    }
}

/// Metrics & pure scroll-overflow math for the Coordinator chat stream progressive opacity + blur edges.
/// Mirrors `SettingsTopScrollFadeScrim` (Raycast-grade progressive translucency, never a hard opaque wall).
enum ChatStreamScrollFadeMetrics {
    static let topFadeHeight: CGFloat = 28
    static let bottomFadeHeight: CGFloat = 22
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

private struct ChatStreamEdgeBlurScrim: View {
    enum Edge { case top, bottom }

    let edge: Edge
    let progress: Double

    private var height: CGFloat {
        edge == .top ? ChatStreamScrollFadeMetrics.topFadeHeight : ChatStreamScrollFadeMetrics.bottomFadeHeight
    }

    private var maxOpacity: Double {
        edge == .top ? ChatStreamScrollFadeMetrics.topBlurMaxOpacity : ChatStreamScrollFadeMetrics.bottomBlurMaxOpacity
    }

    private var alphaMask: LinearGradient {
        LinearGradient(
            stops: ChatStreamScrollFadeMetrics.edgeBlurMaskStops.map {
                Gradient.Stop(color: Color.black.opacity($0.opacity), location: $0.location)
            },
            startPoint: edge == .top ? .top : .bottom,
            endPoint: edge == .top ? .bottom : .top
        )
    }

    var body: some View {
        let clamped = min(1.0, max(0.0, progress))
        Rectangle()
            .fill(.ultraThinMaterial)
            .mask(alphaMask)
            .frame(maxWidth: .infinity)
            .frame(height: height)
            .opacity(clamped * maxOpacity)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }
}

/// Applies Raycast-grade progressive opacity fade + subtle `.ultraThinMaterial` blur dissolution
/// on the top and bottom edges of the Coordinator chat message stream whenever messages overflow,
/// eliminating hard clipping against the header bar and composer tray.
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
                            .init(color: Color.black.opacity(1.0 - 0.94 * top), location: 0.0),
                            .init(color: Color.black.opacity(1.0 - 0.42 * top), location: 0.45),
                            .init(color: Color.black, location: 1.0),
                        ],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                    .frame(height: ChatStreamScrollFadeMetrics.topFadeHeight)

                    Color.black

                    LinearGradient(
                        stops: [
                            .init(color: Color.black, location: 0.0),
                            .init(color: Color.black.opacity(1.0 - 0.38 * bottom), location: 0.55),
                            .init(color: Color.black.opacity(1.0 - 0.90 * bottom), location: 1.0),
                        ],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                    .frame(height: ChatStreamScrollFadeMetrics.bottomFadeHeight)
                }
            }
            .overlay(alignment: .top) {
                ChatStreamEdgeBlurScrim(edge: .top, progress: top)
            }
            .overlay(alignment: .bottom) {
                ChatStreamEdgeBlurScrim(edge: .bottom, progress: bottom)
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

// MARK: - Safe Inline Markdown Rendering for Coordinator Chat Bubbles

struct CoordinatorMarkdownToken: Equatable, Sendable {
    let text: String
    let isBold: Bool
    let isItalic: Bool
    let isCode: Bool
}

enum CoordinatorMarkdownText {
    /// Parses inline Markdown (`**bold**`, `*italic*`, `` `code` ``, `[link](url)`) while
    /// preserving whitespace and newlines, safely falling back to plain text on malformed input
    /// so raw `**` asterisks never clutter chat bubbles.
    static func attributed(from raw: String) -> AttributedString {
        guard !raw.isEmpty else { return AttributedString() }
        let normalized = stripDanglingEmphasisMarkers(raw)
        if let parsed = try? AttributedString(
            markdown: normalized,
            options: .init(
                interpretedSyntax: .inlineOnlyPreservingWhitespace,
                failurePolicy: .returnPartiallyParsedIfPossible
            )
        ) {
            return parsed
        }
        return AttributedString(normalized.replacingOccurrences(of: "**", with: ""))
    }

    /// Splits Markdown text into styled word tokens for fluid blur-in streaming while keeping
    /// inline bold/italic/code formatting active and stripping raw `**` delimiters mid-stream.
    static func streamingTokens(from raw: String) -> [CoordinatorMarkdownToken] {
        guard !raw.isEmpty else { return [] }
        let parsed = attributed(from: raw)
        var result: [CoordinatorMarkdownToken] = []
        for run in parsed.runs {
            let chunk = String(parsed[run.range].characters)
            let intent = run.inlinePresentationIntent ?? []
            let isBold = intent.contains(.stronglyEmphasized)
            let isItalic = intent.contains(.emphasized)
            let isCode = intent.contains(.code)
            for word in chunk.split(whereSeparator: { $0.isWhitespace }) {
                let cleaned = String(word)
                guard !cleaned.isEmpty else { continue }
                result.append(CoordinatorMarkdownToken(
                    text: cleaned,
                    isBold: isBold,
                    isItalic: isItalic,
                    isCode: isCode
                ))
            }
        }
        return result
    }

    /// Removes unmatched trailing `**` markers during partial streaming so raw asterisks
    /// never flash on screen before the closing delimiter arrives.
    static func stripDanglingEmphasisMarkers(_ raw: String) -> String {
        let count = raw.components(separatedBy: "**").count - 1
        guard count > 0, count % 2 != 0 else { return raw }
        if let lastRange = raw.range(of: "**", options: .backwards) {
            var copy = raw
            copy.removeSubrange(lastRange)
            return copy
        }
        return raw
    }
}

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
        CoordinatorMarkdownText.streamingTokens(from: raw).map(\.text)
    }

    private var blurRadius: CGFloat { emanation ? 5.0 : 4.0 }
    private var yOffset: CGFloat { emanation ? 6.0 : 3.0 }
    private var duration: Double { emanation ? 0.24 : 0.24 }

    var body: some View {
        let styledTokens = CoordinatorMarkdownText.streamingTokens(from: text)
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

/// Soft emanating live-speech strip hovering directly above the voice wavelength bar while
/// the user is speaking (`opacity 0->1, blur 6->0, y +8->0`) before settling into the thread.
private struct VoiceWavelengthEmanationStrip: View {
    let text: String
    let reduceMotion: Bool

    var body: some View {
        HStack(spacing: 5) {
            Image(systemName: "waveform")
                .font(.system(size: 9.5, weight: .semibold))
                .foregroundStyle(P.canopy.opacity(0.85))
                .accessibilityHidden(true)

            FluidBlurStreamingText(
                text: text,
                isStreaming: true,
                fontSize: 11.5,
                weight: .medium,
                textColor: P.ink2,
                reduceMotion: reduceMotion,
                emanation: true
            )
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(
            BorderlessTonalGlassWell(cornerRadius: PopoverCoordinatorMetrics.composerTrayRadius, lifted: false)
        )
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Speaking: \(text)")
    }
}
