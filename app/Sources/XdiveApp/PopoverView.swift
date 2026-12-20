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

/// Menu-bar popover: ultra-calm, zero-repetition Liquid Glass command jewel.
/// Width 360, height <= 420.
struct PopoverView: View {
    /// Fixed horizontal width so no child can ever widen or clip the menu-bar popover.
    static let fixedWidth: CGFloat = 360
    /// Hard compact ceiling so the popover never overflows the screen.
    static let maxCompactHeight: CGFloat = 420
    /// Continuous corner radius of the unified popover card silhouette.
    static let cornerRadius: CGFloat = PopoverBubbleShape.defaultCornerRadius
    /// Height of the seamless top arrow caret pointing at the menu-bar icon.
    static let arrowHeight: CGFloat = PopoverBubbleShape.defaultArrowHeight

    @ObservedObject var state: AppState
    var openSettings: () -> Void = {}
    var openGuide: () -> Void = {}
    /// The tallest the box may be on the screen it opens on (`CommandBox.maxHeight`);
    /// nil for previews and `--shot` renders. Always bounded by `maxCompactHeight`.
    var maximumHeight: CGFloat?
    /// Step trace is collapsed by default so the active card reads cleanly in 0.5 seconds.
    var initialStepsExpanded: Bool = false
    /// Whether to include the seamless top arrow caret (true in the menu-bar popover
    /// and screenshots; false in the detached floating panel).
    var showArrow: Bool = true
    /// Horizontal center of the top arrow caret in local coordinates (`0...fixedWidth`).
    /// `nil` centers the caret at `fixedWidth / 2`.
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
    /// Opens the `1 / K / All` live actor surface viewer window for the given actors (empty = all active).
    var onOpenSurfaceViewer: (([ActorSeen]) -> Void)? = nil

    @ViewState private var activityHeight: CGFloat = 0
    @ViewState private var stepsExpanded: Bool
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
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.popoverShotStatic) private var shotStatic

    init(
        state: AppState,
        openSettings: @escaping () -> Void = {},
        openGuide: @escaping () -> Void = {},
        maximumHeight: CGFloat? = nil,
        initialStepsExpanded: Bool = false,
        showArrow: Bool = true,
        arrowOffsetX: CGFloat? = nil,
        isFloating: Bool = false,
        isNearRedockZone: Bool = false,
        onToggleDock: (() -> Void)? = nil,
        onHeaderDragChanged: ((CGPoint) -> Void)? = nil,
        onHeaderDragEnded: (() -> Void)? = nil,
        onOpenSurfaceViewer: (([ActorSeen]) -> Void)? = nil
    ) {
        self.state = state
        self.openSettings = openSettings
        self.openGuide = openGuide
        self.maximumHeight = maximumHeight
        self.initialStepsExpanded = initialStepsExpanded
        self.showArrow = showArrow
        self.arrowOffsetX = arrowOffsetX
        self.isFloating = isFloating
        self.isNearRedockZone = isNearRedockZone
        self.onToggleDock = onToggleDock
        self.onHeaderDragChanged = onHeaderDragChanged
        self.onHeaderDragEnded = onHeaderDragEnded
        self.onOpenSurfaceViewer = onOpenSurfaceViewer
        _stepsExpanded = ViewState(initialValue: initialStepsExpanded)
    }

    /// Effective vertical ceiling when hosted in the menu-bar popover or floating panel.
    var effectiveMaxHeight: CGFloat? {
        maximumHeight.map { min($0, Self.maxCompactHeight) }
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
        let activeArrowHeight: CGFloat = showArrow ? Self.arrowHeight : 0
        let bubbleShape = PopoverBubbleShape(
            cornerRadius: Self.cornerRadius,
            arrowWidth: PopoverBubbleShape.defaultArrowWidth,
            arrowHeight: activeArrowHeight,
            arrowOffsetX: arrowOffsetX
        )

        ZStack(alignment: .top) {
            popoverGlassBacking

            // Continuous optical prism refraction flowing smoothly from the triangle
            // tip (y = 0) down through the header and softly fading to 0 around y = 140pt.
            // Never clipped internally — the outer PopoverBubbleShape is the single clip.
            prismaticEdgeRefraction
                .frame(width: Self.fixedWidth)
                .allowsHitTesting(false)
                .accessibilityHidden(true)

            if !shotStatic && onHeaderDragChanged != nil {
                PopoverDragHandle(
                    isFloating: isFloating,
                    onDragChanged: onHeaderDragChanged,
                    onDragEnded: onHeaderDragEnded
                )
                .frame(width: Self.fixedWidth, height: activeArrowHeight + 16)
            }

            VStack(spacing: 10) {
                header

                coordinatorSection

                if let note = state.brainNote, state.status != .connected, !hasConnectedLiveAgents {
                    brainProblem(note)
                }
                if let offer = state.modelOffer, !hasConnectedLiveAgents {
                    modelOffer(offer)
                }

                askField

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
            .frame(width: Self.fixedWidth)
        }
        .frame(width: Self.fixedWidth)
        .frame(maxHeight: effectiveMaxHeight)
        .fixedSize(horizontal: false, vertical: true)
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
        .contentShape(bubbleShape)
        .animation(.easeOut(duration: 0.18), value: stepsExpanded)
        .animation(Theme.Motion.snappy, value: focusedActorID)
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
    private var prismaticEdgeRefraction: some View {
        let boost: Double = isActivelyEngaged ? 1.0 : 0.65
        return ZStack(alignment: .top) {
            HStack(spacing: -26) {
                Ellipse()
                    .fill(P.prismWarm.opacity(boost))
                    .frame(width: 124, height: 76)
                    .blur(radius: 34)
                Ellipse()
                    .fill(P.prismCoral.opacity(boost))
                    .frame(width: 108, height: 72)
                    .blur(radius: 36)
                Ellipse()
                    .fill(P.prismViolet.opacity(boost))
                    .frame(width: 104, height: 74)
                    .blur(radius: 36)
                Ellipse()
                    .fill(P.prismCobalt.opacity(boost))
                    .frame(width: 120, height: 76)
                    .blur(radius: 34)
            }
            .offset(x: 8, y: -24)
        }
        .frame(width: Self.fixedWidth, height: 148, alignment: .top)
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
                if let onToggleDock {
                    CompactHeaderIconButton(
                        icon: isFloating ? "arrow.up.to.line" : "macwindow.on.rectangle",
                        tooltip: isFloating ? "Dock back to menu bar" : "Undock as floating panel"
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
        let coordinatorOnline = state.status == .connected || state.coordinatorActor != nil || hasPending

        return VStack(alignment: .leading, spacing: 0) {
            Button {
                state.onOpenCoordinatorDesk?()
            } label: {
                HStack(spacing: 8) {
                    ZStack(alignment: .bottomTrailing) {
                        LivingActorAvatar(
                            actorId: coordinatorAvatarKey,
                            size: 22,
                            speaking: state.coordinatorActor?.speaking ?? false,
                            speechLevel: 0,
                            provider: state.coordinatorActor?.provider
                        )
                        Circle()
                            .fill(hasPending ? P.canopy : (coordinatorOnline ? P.landed : P.ink3))
                            .frame(width: 7, height: 7)
                            .overlay(Circle().stroke(P.surface, lineWidth: 1.25))
                            .offset(x: 1, y: 1)
                            .accessibilityHidden(true)
                    }
                    .frame(width: 24, height: 24)

                    HStack(spacing: 4) {
                        Text(coordinatorName)
                            .font(.system(size: 12.5, weight: .semibold))
                            .foregroundStyle(P.ink)
                            .lineLimit(1)
                        Text("· Coordinator")
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(P.ink3)
                            .lineLimit(1)
                    }
                    .layoutPriority(1)

                    Spacer(minLength: 6)

                    if hasPending {
                        Text("\(pendingCount) waiting")
                            .font(.system(size: 10.5, weight: .semibold).monospacedDigit())
                            .foregroundStyle(P.buttonPrimaryText)
                            .padding(.horizontal, 7)
                            .frame(height: 19)
                            .background(Capsule(style: .continuous).fill(P.canopy))
                            .fixedSize()
                    } else {
                        Text("Ask")
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(coordinatorHovered ? P.ink : P.ink2)
                            .fixedSize()
                    }

                    Image(systemName: "chevron.right")
                        .font(.system(size: 9.5, weight: .semibold))
                        .foregroundStyle(coordinatorHovered ? P.ink : P.ink3)
                }
                .padding(.horizontal, 10)
                .frame(maxWidth: .infinity)
                .frame(height: 34)
                .contentShape(Rectangle())
            }
            .buttonStyle(TactilePressStyle())
            .onHover { coordinatorHovered = $0 }
            .accessibilityLabel(hasPending
                ? "\(coordinatorName), Coordinator, \(pendingCount) waiting. Open Coordinator Desk"
                : "\(coordinatorName), Coordinator. Open Coordinator Desk")
            .xdiveTooltip("Open Coordinator Desk", shortcut: "⌘⇧K")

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
                        ForEach(Array(actions.enumerated()), id: \.element.id) { index, choice in
                            let isPrimary = index == 0 || choice.isPrimaryAction
                            Button {
                                Task { @MainActor in
                                    await state.respondToDecision(id: decision.id, choice: choice.id)
                                }
                            } label: {
                                Text(choice.label)
                                    .font(.system(size: 11.5, weight: isPrimary ? .semibold : .medium))
                                    .foregroundStyle(isPrimary ? P.buttonPrimaryText : P.ink2)
                                    .lineLimit(1)
                                    .truncationMode(.tail)
                                    .padding(.horizontal, 10)
                                    .frame(maxWidth: isPrimary ? .infinity : nil)
                                    .frame(height: 28)
                                    .background {
                                        if isPrimary {
                                            TactileButtonFace(primary: true, pressed: false, cornerRadius: Theme.Radius.button)
                                        } else {
                                            RoundedRectangle(cornerRadius: Theme.Radius.button, style: .continuous)
                                                .fill(P.glassElevated)
                                                .overlay(
                                                    RoundedRectangle(cornerRadius: Theme.Radius.button, style: .continuous)
                                                        .strokeBorder(P.glassBorder, lineWidth: 0.5)
                                                )
                                        }
                                    }
                                    .contentShape(RoundedRectangle(cornerRadius: Theme.Radius.button, style: .continuous))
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
                                .foregroundStyle(P.ink2)
                                .padding(.horizontal, 9)
                                .frame(height: 28)
                                .glassControlFace(elevated: true, cornerRadius: Theme.Radius.button)
                            }
                            .buttonStyle(TactilePressStyle())
                            .accessibilityLabel("Open proof for \(decision.title)")
                            .xdiveTooltip("Open proof", visibleTriggerLabel: "Proof")
                        }
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 9)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .glassControlFace(elevated: hasPending, hovered: !hasPending && coordinatorHovered, cornerRadius: Theme.Radius.card)
        .overlay(
            RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous)
                .strokeBorder(hasPending ? P.canopy.opacity(0.45) : Color.clear, lineWidth: 0.75)
                .allowsHitTesting(false)
        )
        .animation(Theme.Motion.snappy, value: state.pendingDecisions)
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
            if isLiveOn {
                state.setLive(false)
            } else if state.listening {
                state.stopListening()
            } else {
                state.startListening()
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

    var footer: some View {
        VStack(alignment: .leading, spacing: 8) {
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
                        onLoadHarnesses: { actor in loadInstalledHarnesses(for: actor) },
                        onOpenIn: { actor, harness in openActor(actor, in: harness) },
                        onSendMessage: { actor, text in await sendMessage(to: actor, text: text) },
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
                    Text("Hold \(state.companion.talk.display) to talk")
                        .font(.system(size: 11.5, weight: .regular))
                        .foregroundStyle(P.ink3)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .layoutPriority(0)
                }

                FooterLiveButton(
                    icon: "waveform",
                    label: isLiveOn ? "Live" : "Talk",
                    active: isLiveOn,
                    tooltip: isLiveOn ? (state.liveDetail ?? "Live voice is on — click to stop") : "Talk while xdive watches and acts"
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
                    compact: false,
                    time: t,
                    ribbonCount: 14,
                    reduceMotion: reduceMotion,
                    preSmoothed: !shotStatic
                )
                .frame(maxWidth: .infinity)
            }
            .frame(maxWidth: .infinity)
            .frame(height: 40)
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
    let action: () -> Void
    @ViewState private var hovered = false

    var body: some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(destructive && hovered ? P.cutaway : (hovered ? P.ink : P.ink2))
                .frame(width: 24, height: 24)
                .background(
                    RoundedRectangle(cornerRadius: Theme.Radius.chip, style: .continuous)
                        .fill(hovered ? (destructive ? P.cutaway.opacity(0.12) : P.glassHover) : Color.clear)
                )
                .contentShape(RoundedRectangle(cornerRadius: Theme.Radius.chip, style: .continuous))
        }
        .buttonStyle(TactilePressStyle())
        .onHover { hovered = $0 }
        .xdiveTooltip(tooltip, shortcut: shortcut)
        .accessibilityLabel(tooltip)
    }
}

/// Live horizontal arrow-caret and dock/floating anchor shared between `AppDelegate`'s borderless
/// `PopoverPanel` and SwiftUI `PopoverView` so clamping near display edges or tearing off into
/// a floating panel updates seamlessly without tearing down the view hierarchy.
final class PopoverAnchorState: ObservableObject {
    @Published var arrowOffsetX: CGFloat?
    @Published var isFloating: Bool = false
    @Published var isNearRedockZone: Bool = false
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

/// Host wrapper for `PopoverPanel`: relays live layout height changes back to
/// AppKit so the arrow tip stays pinned beneath the `X` menu-bar icon while
/// macOS WindowServer (`panel.hasShadow = true`) casts a native unclipped shadow
/// around `PopoverBubbleShape`'s alpha channel.
struct PopoverPanelHostView: View {
    @ObservedObject var anchor: PopoverAnchorState
    let buildContent: (CGFloat?, Bool, Bool) -> PopoverView
    let onSizeChange: (CGSize) -> Void

    var body: some View {
        buildContent(anchor.arrowOffsetX, anchor.isFloating, anchor.isNearRedockZone)
            .onGeometryChange(for: CGSize.self, of: { $0.size }) { size in
                guard size.width > 0, size.height > 0 else { return }
                onSizeChange(size)
            }
            .padding(.top, PopoverPlacement.shadowTop)
            .padding(.bottom, PopoverPlacement.shadowBottom)
            .padding(.horizontal, PopoverPlacement.shadowHorizontal)
    }
}
