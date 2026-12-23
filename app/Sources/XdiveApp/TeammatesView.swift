import AppKit
import XdiveClient
import XdiveCore
import SwiftUI

/// Pure N×N actor targeting selection transitions (`[]` = ALL live agents).
enum TeammatesSelection {
    /// Applies a chip tap to `currentTargets`:
    /// - `additive == true` (Shift/Cmd-click or context-menu toggle): toggles `tappedID` in or out of the subset.
    /// - `additive == false` (plain click): selects only `[tappedID]`, or clears back to `[]` (ALL) if `[tappedID]` was already the sole target.
    static func apply(tappedID: String, currentTargets: [String], additive: Bool) -> [String] {
        if additive {
            var next = currentTargets
            if let idx = next.firstIndex(of: tappedID) {
                next.remove(at: idx)
            } else {
                next.append(tappedID)
            }
            return next
        }
        if currentTargets == [tappedID] {
            return []
        }
        return [tappedID]
    }

    /// Prunes targeted IDs that are no longer in the live visible strip, preserving order.
    static func prune(_ currentTargets: [String], keeping visibleIDs: Set<String>) -> [String] {
        currentTargets.filter { visibleIDs.contains($0) }
    }

    /// Resolves `@Name` mentions in a typed message directly to connected peer actor IDs
    /// so xdive steers peers over `actor_steer` / `xdive-daemon mcp` with zero LLM middleman.
    static func resolveMentionedActorIDs(in text: String, actors: [ActorSeen]) -> [String] {
        guard !actors.isEmpty, text.contains("@") else { return [] }
        let lower = text.lowercased()
        var matched: [String] = []
        for actor in actors {
            let candidates = [
                actor.name.trimmingCharacters(in: .whitespacesAndNewlines),
                ActiveActors.shortName(for: actor.name).trimmingCharacters(in: .whitespacesAndNewlines),
            ].filter { !$0.isEmpty }
            let hit = candidates.contains { candidate in
                let token = "@\(candidate.lowercased())"
                guard let range = lower.range(of: token) else { return false }
                let beforeOK = range.lowerBound == lower.startIndex
                    || lower[lower.index(before: range.lowerBound)].isWhitespace
                let afterOK = range.upperBound == lower.endIndex
                    || !lower[range.upperBound].isLetter && !lower[range.upperBound].isNumber
                return beforeOK && afterOK
            }
            if hit && !matched.contains(actor.id) {
                matched.append(actor.id)
            }
        }
        return matched
    }
}

/// Compact single-line horizontal strip of ALL live active agents (horizontally scrollable).
/// Click any chip to focus/target that agent (click again to return to ALL); Shift/⌘-click or right-click
/// to toggle multi-target subsets (N×N). Shares `ActiveActors`, `AgentOpenInPopover`, and `FocusedActorDetailStrip`
/// directly from `XdiveClient` so Menu Bar and floating on-screen actor cursors/avatars stay 100% unified.
struct TeammatesView: View {
    let actors: [ActorSeen]
    var connectedNames: Set<String> = []
    var speechLevel: Double = 0
    var attentionActorID: String? = nil
    @Binding var focusedActorID: String?
    @Binding var targetedActorIDs: [String]
    var showFocusedDetail: Bool = true
    var installedHarnesses: [InstalledHarnessItem] = []
    var loadingHarnesses: Bool = false
    var inviteCopied: Bool = false
    var onLoadHarnesses: ((ActorSeen) -> Void)? = nil
    var onOpenIn: ((ActorSeen, InstalledHarnessItem) -> Void)? = nil
    var onSendMessage: ((ActorSeen, String) async -> Bool)? = nil
    var onInvite: ((ActorSeen) -> Void)? = nil
    var onLeave: ((ActorSeen) -> Void)? = nil
    var onRename: ((ActorSeen) -> Void)? = nil
    var onRenameInline: ((ActorSeen, String) -> Void)? = nil
    var onSetRole: ((ActorSeen) -> Void)? = nil
    var onClearRole: ((ActorSeen) -> Void)? = nil
    var onRequestOpenIn: ((ActorSeen) -> Void)? = nil
    var onRequestMessage: ((ActorSeen) -> Void)? = nil
    var onSelectTargets: (([String]) -> Void)? = nil
    var onViewSurface: ((ActorSeen) -> Void)? = nil
    var onViewAllSurfaces: (() -> Void)? = nil
    var onDropNote: ((ActorSeen) -> Void)? = nil
    var mutedActorIDs: Set<String> = []
    var isLiveDuplex: Bool = false
    var onToggleMute: ((ActorSeen) -> Void)? = nil
    @ViewState private var localOpenInPresented = false
    @ViewState private var localMessageExpanded = false
    @StateObject private var hoverGlance = ActorHoverGlanceController()
    @Environment(\.popoverShotStatic) private var shotStatic

    init(
        actors: [ActorSeen],
        connectedNames: Set<String> = [],
        speechLevel: Double = 0,
        attentionActorID: String? = nil,
        focusedActorID: Binding<String?> = .constant(nil),
        targetedActorIDs: Binding<[String]> = .constant([]),
        showFocusedDetail: Bool = true,
        installedHarnesses: [InstalledHarnessItem] = [],
        loadingHarnesses: Bool = false,
        inviteCopied: Bool = false,
        mutedActorIDs: Set<String> = [],
        isLiveDuplex: Bool = false,
        onLoadHarnesses: ((ActorSeen) -> Void)? = nil,
        onOpenIn: ((ActorSeen, InstalledHarnessItem) -> Void)? = nil,
        onSendMessage: ((ActorSeen, String) async -> Bool)? = nil,
        onToggleMute: ((ActorSeen) -> Void)? = nil,
        onInvite: ((ActorSeen) -> Void)? = nil,
        onLeave: ((ActorSeen) -> Void)? = nil,
        onRename: ((ActorSeen) -> Void)? = nil,
        onRenameInline: ((ActorSeen, String) -> Void)? = nil,
        onSetRole: ((ActorSeen) -> Void)? = nil,
        onClearRole: ((ActorSeen) -> Void)? = nil,
        onRequestOpenIn: ((ActorSeen) -> Void)? = nil,
        onRequestMessage: ((ActorSeen) -> Void)? = nil,
        onSelectTargets: (([String]) -> Void)? = nil,
        onViewSurface: ((ActorSeen) -> Void)? = nil,
        onViewAllSurfaces: (() -> Void)? = nil,
        onDropNote: ((ActorSeen) -> Void)? = nil
    ) {
        self.actors = actors
        self.connectedNames = connectedNames
        self.speechLevel = speechLevel
        self.attentionActorID = attentionActorID
        self._focusedActorID = focusedActorID
        self._targetedActorIDs = targetedActorIDs
        self.showFocusedDetail = showFocusedDetail
        self.installedHarnesses = installedHarnesses
        self.loadingHarnesses = loadingHarnesses
        self.inviteCopied = inviteCopied
        self.mutedActorIDs = mutedActorIDs
        self.isLiveDuplex = isLiveDuplex
        self.onLoadHarnesses = onLoadHarnesses
        self.onOpenIn = onOpenIn
        self.onSendMessage = onSendMessage
        self.onToggleMute = onToggleMute
        self.onInvite = onInvite
        self.onLeave = onLeave
        self.onRename = onRename
        self.onRenameInline = onRenameInline
        self.onSetRole = onSetRole
        self.onClearRole = onClearRole
        self.onRequestOpenIn = onRequestOpenIn
        self.onRequestMessage = onRequestMessage
        self.onSelectTargets = onSelectTargets
        self.onViewSurface = onViewSurface
        self.onViewAllSurfaces = onViewAllSurfaces
        self.onDropNote = onDropNote
    }

    private var strip: ActiveActors.Strip {
        ActiveActors.strip(from: actors, connectedNames: connectedNames)
    }

    private var focusedActor: ActorSeen? {
        guard let id = focusedActorID else { return nil }
        return strip.visible.first { $0.id == id }
    }

    private func updateSelection(tapped actor: ActorSeen, additive: Bool) {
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
        onSelectTargets?(nextTargets)
    }

    private func clearSelection() {
        withAnimation(Theme.Motion.snappy) {
            targetedActorIDs = []
            focusedActorID = nil
        }
        onSelectTargets?([])
    }

    var body: some View {
        let current = strip
        let activeSpeechLevel = current.visible.contains(where: \.speaking) ? speechLevel : 0
        if !current.visible.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                TeammatesScrollStripView(
                    visible: current.visible,
                    overflowCount: current.overflowCount,
                    connectedNames: connectedNames,
                    speakingSpeechLevel: activeSpeechLevel,
                    attentionActorID: attentionActorID,
                    focusedActorID: focusedActorID,
                    targetedActorIDs: Set(targetedActorIDs),
                    isLiveDuplex: isLiveDuplex,
                    shotStatic: shotStatic,
                    hasOpenIn: onRequestOpenIn != nil || onOpenIn != nil,
                    hasMessage: onRequestMessage != nil || onSendMessage != nil,
                    hasInvite: onInvite != nil,
                    hasLeave: onLeave != nil,
                    hasRename: onRename != nil,
                    hasViewSurface: onViewSurface != nil,
                    hasViewAllSurfaces: onViewAllSurfaces != nil,
                    onTap: { actor in
                        hoverGlance.dismissImmediately()
                        let additive = !NSEvent.modifierFlags.intersection([.shift, .command]).isEmpty
                        updateSelection(tapped: actor, additive: additive)
                    },
                    onHoverActor: { actor, avatarKey, isHovering, anchorRect in
                        guard !shotStatic else { return }
                        hoverGlance.onLoadHarnesses = onLoadHarnesses
                        hoverGlance.onOpenIn = onOpenIn
                        hoverGlance.onSendMessage = onSendMessage
                        hoverGlance.onToggleMute = onToggleMute
                        hoverGlance.onInvite = onInvite
                        hoverGlance.onLeave = onLeave
                        hoverGlance.onRename = onRename
                        hoverGlance.onRenameInline = onRenameInline
                        hoverGlance.onViewSurface = onViewSurface
                        hoverGlance.state.installedHarnesses = installedHarnesses
                        hoverGlance.state.loadingHarnesses = loadingHarnesses
                        hoverGlance.state.inviteCopied = inviteCopied
                        hoverGlance.state.mutedActorIDs = mutedActorIDs
                        if isHovering {
                            hoverGlance.beginHover(
                                actor: actor,
                                avatarKey: avatarKey,
                                anchorRect: anchorRect,
                                connectedNames: connectedNames,
                                needsAttention: attentionActorID == actor.id,
                                speechLevel: actor.speaking ? speechLevel : 0
                            )
                        } else {
                            hoverGlance.endHover(actorID: actor.id)
                        }
                    },
                    onToggleTarget: { actor in
                        hoverGlance.dismissImmediately()
                        updateSelection(tapped: actor, additive: true)
                    },
                    onClearTargets: {
                        hoverGlance.dismissImmediately()
                        clearSelection()
                    },
                    onOpenIn: { actor in
                        hoverGlance.dismissImmediately()
                        withAnimation(Theme.Motion.snappy) {
                            targetedActorIDs = [actor.id]
                            focusedActorID = actor.id
                        }
                        onSelectTargets?([actor.id])
                        if let onRequestOpenIn {
                            onRequestOpenIn(actor)
                        } else {
                            onLoadHarnesses?(actor)
                            localOpenInPresented = true
                        }
                    },
                    onMessage: { actor in
                        hoverGlance.dismissImmediately()
                        withAnimation(Theme.Motion.snappy) {
                            targetedActorIDs = [actor.id]
                            focusedActorID = actor.id
                        }
                        onSelectTargets?([actor.id])
                        if let onRequestMessage {
                            onRequestMessage(actor)
                        } else {
                            localMessageExpanded = true
                        }
                    },
                    onInvite: { actor in
                        hoverGlance.dismissImmediately()
                        onInvite?(actor)
                    },
                    onLeave: { actor in
                        hoverGlance.dismissImmediately()
                        onLeave?(actor)
                    },
                    onRename: { actor in
                        hoverGlance.dismissImmediately()
                        onRename?(actor)
                    },
                    onSetRole: onSetRole.map { cb in { actor in
                        hoverGlance.dismissImmediately()
                        cb(actor)
                    }},
                    onClearRole: onClearRole.map { cb in { actor in
                        hoverGlance.dismissImmediately()
                        cb(actor)
                    }},
                    onViewSurface: { actor in
                        hoverGlance.dismissImmediately()
                        onViewSurface?(actor)
                    },
                    onViewAllSurfaces: {
                        hoverGlance.dismissImmediately()
                        onViewAllSurfaces?()
                    },
                    onDropNote: onDropNote.map { cb in { actor in
                        hoverGlance.dismissImmediately()
                        cb(actor)
                    }}
                )
                .equatable()

                if showFocusedDetail, let selected = focusedActor {
                    FocusedActorDetailStrip(
                        actor: selected,
                        connectedNames: connectedNames,
                        installedHarnesses: installedHarnesses,
                        loadingHarnesses: loadingHarnesses,
                        inviteCopied: inviteCopied,
                        isMuted: mutedActorIDs.contains(selected.id) || mutedActorIDs.contains(selected.name.lowercased()),
                        openInPresented: $localOpenInPresented,
                        messageExpanded: $localMessageExpanded,
                        onLoadHarnesses: { onLoadHarnesses?(selected) },
                        onOpenIn: onOpenIn,
                        onSendMessage: onSendMessage,
                        onToggleMute: onToggleMute,
                        onInvite: onInvite,
                        onLeave: onLeave,
                        onRename: onRename
                    )
                }
            }
            .onChange(of: installedHarnesses) { _, next in
                hoverGlance.state.installedHarnesses = next
            }
            .onChange(of: loadingHarnesses) { _, next in
                hoverGlance.state.loadingHarnesses = next
            }
            .onChange(of: inviteCopied) { _, next in
                hoverGlance.state.inviteCopied = next
            }
            .onChange(of: mutedActorIDs) { _, next in
                hoverGlance.state.mutedActorIDs = next
            }
            .onChange(of: actors) { _, next in
                if let currentID = hoverGlance.state.actor?.id,
                   let updated = next.first(where: { $0.id == currentID }) {
                    hoverGlance.state.actor = updated
                    let ordered = isLiveDuplex
                        ? strip.visible.filter { ActorCapabilities.supportsLiveStream($0) } + strip.visible.filter { !ActorCapabilities.supportsLiveStream($0) }
                        : strip.visible
                    let keys = PopoverView.distinctAvatarKeys(for: ordered)
                    if let stableKey = keys[currentID] {
                        hoverGlance.state.avatarKey = stableKey
                    }
                }
            }
            .onDisappear {
                hoverGlance.dismissImmediately()
            }
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Active agents")
        }
    }
}

/// Isolated `Equatable` horizontal scroll strip for live agent chips.
/// Never depends on `micLevel` or transient hover states in `PopoverView`, so SwiftUI skips
/// diffing/recreating the `ScrollView(.horizontal)` during voice updates and keeps ProMotion
/// horizontal trackpad scrolling completely silky with zero offset jumps.
struct TeammatesScrollStripView: View, Equatable {
    let visible: [ActorSeen]
    let overflowCount: Int
    let connectedNames: Set<String>
    var speakingSpeechLevel: Double = 0
    let attentionActorID: String?
    let focusedActorID: String?
    var targetedActorIDs: Set<String> = []
    var isLiveDuplex: Bool = false
    let shotStatic: Bool
    let hasOpenIn: Bool
    let hasMessage: Bool
    let hasInvite: Bool
    let hasLeave: Bool
    let hasRename: Bool
    var hasViewSurface: Bool = false
    var hasViewAllSurfaces: Bool = false
    let onTap: (ActorSeen) -> Void
    var onHoverActor: ((ActorSeen, String, Bool, CGRect?) -> Void)? = nil
    var onToggleTarget: ((ActorSeen) -> Void)? = nil
    var onClearTargets: (() -> Void)? = nil
    let onOpenIn: (ActorSeen) -> Void
    let onMessage: (ActorSeen) -> Void
    let onInvite: (ActorSeen) -> Void
    let onLeave: (ActorSeen) -> Void
    let onRename: (ActorSeen) -> Void
    var onSetRole: ((ActorSeen) -> Void)? = nil
    var onClearRole: ((ActorSeen) -> Void)? = nil
    var onViewSurface: ((ActorSeen) -> Void)? = nil
    var onViewAllSurfaces: (() -> Void)? = nil
    var onDropNote: ((ActorSeen) -> Void)? = nil

    static func == (lhs: TeammatesScrollStripView, rhs: TeammatesScrollStripView) -> Bool {
        lhs.visible == rhs.visible
            && lhs.overflowCount == rhs.overflowCount
            && lhs.connectedNames == rhs.connectedNames
            && abs(lhs.speakingSpeechLevel - rhs.speakingSpeechLevel) < 0.05
            && lhs.attentionActorID == rhs.attentionActorID
            && lhs.focusedActorID == rhs.focusedActorID
            && lhs.targetedActorIDs == rhs.targetedActorIDs
            && lhs.isLiveDuplex == rhs.isLiveDuplex
            && lhs.shotStatic == rhs.shotStatic
            && lhs.hasOpenIn == rhs.hasOpenIn
            && lhs.hasMessage == rhs.hasMessage
            && lhs.hasInvite == rhs.hasInvite
            && lhs.hasLeave == rhs.hasLeave
            && lhs.hasRename == rhs.hasRename
            && lhs.hasViewSurface == rhs.hasViewSurface
            && lhs.hasViewAllSurfaces == rhs.hasViewAllSurfaces
    }

    private var trailingFadeMask: some View {
        HStack(spacing: 0) {
            Color.black
            LinearGradient(
                colors: [Color.black, Color.clear],
                startPoint: .leading,
                endPoint: .trailing
            )
            .frame(width: 18)
        }
    }

    private var stripHeight: CGFloat {
        visible.contains { ActiveActors.cleanedSessionTitle(for: $0) != nil } ? 44 : 28
    }

    private var chipRow: some View {
        let ordered = isLiveDuplex
            ? visible.filter { ActorCapabilities.supportsLiveStream($0) } + visible.filter { !ActorCapabilities.supportsLiveStream($0) }
            : visible
        let avatarKeys = PopoverView.distinctAvatarKeys(for: ordered)
        let rowHeight = stripHeight
        return HStack(spacing: ScreenLookControlMetrics.gap) {
            ForEach(ordered, id: \.id) { actor in
                let isOnCall = ActiveActors.isOnCall(actor, connectedNames: connectedNames)
                let avatarKey = avatarKeys[actor.id] ?? PopoverView.avatarIdentityKey(for: actor)
                let isTargeted = targetedActorIDs.contains(actor.id)
                let turnOnlyDisabled = isLiveDuplex && !ActorCapabilities.supportsLiveStream(actor)
                ActorChip(
                    actor: actor,
                    avatarKey: avatarKey,
                    isOnCall: isOnCall,
                    speechLevel: actor.speaking ? speakingSpeechLevel : 0,
                    needsAttention: attentionActorID == actor.id,
                    selected: !turnOnlyDisabled && (isTargeted || focusedActorID == actor.id),
                    targeted: !turnOnlyDisabled && isTargeted,
                    hasAnyTargets: !targetedActorIDs.isEmpty,
                    tallTile: rowHeight > 30,
                    shotStatic: shotStatic,
                    onTap: {
                        guard !turnOnlyDisabled else { return }
                        onTap(actor)
                    },
                    onHoverChange: onHoverActor.map { cb in { inside, rect in cb(actor, avatarKey, inside, rect) } },
                    onToggleTarget: turnOnlyDisabled ? nil : onToggleTarget.map { cb in { cb(actor) } },
                    onClearTargets: onClearTargets,
                    onOpenIn: hasOpenIn ? { onOpenIn(actor) } : nil,
                    onMessage: hasMessage ? { onMessage(actor) } : nil,
                    onInvite: (!isOnCall && hasInvite) ? { onInvite(actor) } : nil,
                    onLeave: (isOnCall && hasLeave) ? { onLeave(actor) } : nil,
                    onRename: hasRename ? { onRename(actor) } : nil,
                    onSetRole: onSetRole.map { cb in { cb(actor) } },
                    onClearRole: (onClearRole != nil && (actor.ephemeralRole?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false))
                        ? { onClearRole?(actor) }
                        : nil,
                    onViewSurface: hasViewSurface ? { onViewSurface?(actor) } : nil,
                    onViewAllSurfaces: hasViewAllSurfaces ? { onViewAllSurfaces?() } : nil,
                    onDropNote: onDropNote.map { cb in { cb(actor) } }
                )
                .opacity(turnOnlyDisabled ? 0.42 : 1.0)
            }
            if overflowCount > 0 {
                Text("+\(overflowCount)")
                    .font(.system(size: 11, weight: .medium).monospacedDigit())
                    .foregroundStyle(P.ink2)
                    .padding(.horizontal, 7)
                    .frame(height: rowHeight)
                    .glassControlFace(elevated: false, cornerRadius: Theme.Radius.button)
                    .xdiveTooltip("\(overflowCount) more active agents", visibleTriggerLabel: "+\(overflowCount)")
            }
        }
        .padding(.trailing, 14)
        .frame(height: rowHeight)
    }

    var body: some View {
        let rowHeight = stripHeight
        Group {
            if shotStatic {
                // ImageRenderer skips AppKit-backed NSScrollView; mirror the exact
                // horizontal scroll viewport so static PNG captures show every chip & fade.
                Color.clear
                    .frame(maxWidth: .infinity)
                    .frame(height: rowHeight)
                    .overlay(alignment: .leading) {
                        chipRow
                            .fixedSize(horizontal: true, vertical: false)
                    }
                    .clipped()
            } else {
                ScrollView(.horizontal, showsIndicators: false) {
                    chipRow
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .frame(height: rowHeight)
        .mask(trailingFadeMask)
    }
}

/// One live agent tile: 3-icon `[Avatar(statusRing)]⫘[Harness]⫘[Model]` + Agent Name on line 1,
/// with Session Thread Name cleanly left-aligned below the icons on line 2 so tiles stay compact.
private struct ActorChip: View {
    let actor: ActorSeen
    var avatarKey: String? = nil
    var isOnCall: Bool = false
    var speechLevel: Double = 0
    var needsAttention = false
    var selected = false
    var targeted = false
    var hasAnyTargets = false
    var tallTile = false
    var shotStatic = false
    var onTap: () -> Void = {}
    var onHoverChange: ((Bool, CGRect?) -> Void)? = nil
    var onToggleTarget: (() -> Void)? = nil
    var onClearTargets: (() -> Void)? = nil
    var onOpenIn: (() -> Void)? = nil
    var onMessage: (() -> Void)? = nil
    var onInvite: (() -> Void)? = nil
    var onLeave: (() -> Void)? = nil
    var onRename: (() -> Void)? = nil
    var onSetRole: (() -> Void)? = nil
    var onClearRole: (() -> Void)? = nil
    var onViewSurface: (() -> Void)? = nil
    var onViewAllSurfaces: (() -> Void)? = nil
    var onDropNote: (() -> Void)? = nil
    @ViewState private var hovered = false
    @ViewState private var hoverAnchor = ActorHoverAnchorBox()

    private var isWorking: Bool {
        guard let work = actor.working_on else { return false }
        return !work.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var displayName: String { ActiveActors.shortName(for: actor.name) }
    private var resolvedAvatarKey: String { avatarKey ?? PopoverView.avatarIdentityKey(for: actor) }
    private var chipLabel: String? { ActiveActors.chipLabel(for: actor) }
    private var resolvedProvider: String? { ActiveActors.provider(for: actor) }
    private var actorStatus: ActorAvatarStatus {
        ActiveActors.status(for: actor, needsAttention: needsAttention)
    }

    var body: some View {
        let isRaised = selected || actor.speaking || needsAttention || isOnCall
        let hm = ActiveActors.harnessAndModel(for: actor)
        let sessionTitle = ActiveActors.cleanedSessionTitle(for: actor)
        let tileHeight: CGFloat = tallTile ? 44 : 28
        return Button(action: onTap) {
            Group {
                if tallTile {
                    VStack(alignment: .leading, spacing: 2.5) {
                        HStack(spacing: 6) {
                            AmbientActorIdentityStack(
                                actorId: resolvedAvatarKey,
                                size: 20,
                                status: actorStatus,
                                speechLevel: actor.speaking ? speechLevel : 0,
                                provider: resolvedProvider,
                                harness: hm.harness,
                                model: hm.model
                            )
                            if let label = chipLabel {
                                Text(label)
                                    .font(.system(size: 11.5, weight: isRaised ? .semibold : .medium))
                                    .foregroundStyle(isRaised ? P.ink : P.ink2)
                                    .lineLimit(1)
                                    .truncationMode(.tail)
                            }
                        }

                        if let sessionTitle {
                            Text(sessionTitle)
                                .font(.system(size: 10, weight: .regular))
                                .foregroundStyle(P.ink2)
                                .lineLimit(1)
                                .truncationMode(.tail)
                        }
                    }
                    .frame(minWidth: 104, maxWidth: 164, alignment: .leading)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                } else if let label = chipLabel {
                    HStack(spacing: 6) {
                        AmbientActorIdentityStack(
                            actorId: resolvedAvatarKey,
                            size: 22,
                            status: actorStatus,
                            speechLevel: actor.speaking ? speechLevel : 0,
                            provider: resolvedProvider,
                            harness: hm.harness,
                            model: hm.model
                        )

                        Text(label)
                            .font(.system(size: 11.5, weight: isRaised ? .semibold : .medium))
                            .foregroundStyle(isRaised ? P.ink : P.ink2)
                            .lineLimit(1)
                            .truncationMode(.tail)
                            .frame(maxWidth: 110, alignment: .leading)
                    }
                    // Equal leading & vertical inset around the 22pt avatar inside the 28pt chip (`(28 - 22) / 2 == 3pt`).
                    .padding(.leading, 3)
                    .padding(.trailing, 9)
                } else {
                    AmbientActorIdentityStack(
                        actorId: resolvedAvatarKey,
                        size: 22,
                        status: actorStatus,
                        speechLevel: actor.speaking ? speechLevel : 0,
                        provider: resolvedProvider,
                        harness: hm.harness,
                        model: hm.model
                    )
                    .padding(.horizontal, 3)
                }
            }
            .frame(height: tileHeight)
            .glassControlFace(elevated: isRaised, hovered: hovered, cornerRadius: tallTile ? Theme.Radius.card : Theme.Radius.button)
            .overlay {
                if targeted {
                    RoundedRectangle(cornerRadius: tallTile ? Theme.Radius.card : Theme.Radius.button, style: .continuous)
                        .strokeBorder(Theme.Palette.canopy.opacity(0.65), lineWidth: 1)
                }
            }
            .background {
                if !shotStatic {
                    ActorHoverAnchorRepresentable(box: hoverAnchor)
                        .allowsHitTesting(false)
                }
            }
        }
        .buttonStyle(TactilePressStyle())
        .onHover { isInside in
            hovered = isInside
            onHoverChange?(isInside, isInside ? hoverAnchor.quartzScreenRect() : nil)
        }
        .contextMenu {
            if let onToggleTarget {
                Button {
                    onToggleTarget()
                } label: {
                    Label(
                        targeted ? "Remove from targets" : "Add to targets",
                        systemImage: targeted ? "minus.circle" : "plus.circle"
                    )
                }
            }
            if hasAnyTargets, let onClearTargets {
                Button {
                    onClearTargets()
                } label: {
                    Label("Target all agents", systemImage: "person.3")
                }
            }
            if onToggleTarget != nil || (hasAnyTargets && onClearTargets != nil) {
                Divider()
            }
            if let onOpenIn {
                Button {
                    onOpenIn()
                } label: {
                    Label("Open in…", systemImage: "arrow.up.forward.app")
                }
            }
            if let onViewSurface {
                Button {
                    onViewSurface()
                } label: {
                    Label("View live surface", systemImage: "rectangle.inset.filled.on.rectangle")
                }
            }
            if let onViewAllSurfaces {
                Button {
                    onViewAllSurfaces()
                } label: {
                    Label("View all surfaces", systemImage: "square.grid.2x2")
                }
            }
            if let onMessage {
                Button {
                    onMessage()
                } label: {
                    Label("Message \(displayName)…", systemImage: "bubble.left")
                }
            }
            if let onDropNote {
                Button {
                    onDropNote()
                } label: {
                    Label("Drop note…", systemImage: "tray.and.arrow.down")
                }
            }
            if let onInvite {
                Button {
                    onInvite()
                } label: {
                    Label("Invite to call", systemImage: "person.badge.plus")
                }
            }
            if let onLeave {
                Button(role: .destructive) {
                    onLeave()
                } label: {
                    Label("Kick from call", systemImage: "phone.down")
                }
            }
            if onSetRole != nil || onClearRole != nil || onRename != nil {
                Divider()
            }
            if let onSetRole {
                Button {
                    onSetRole()
                } label: {
                    Label("Set role…", systemImage: "tag")
                }
            }
            if let onClearRole {
                Button {
                    onClearRole()
                } label: {
                    Label("Clear role", systemImage: "tag.slash")
                }
            }
            if let onRename {
                Button {
                    onRename()
                } label: {
                    Label("Rename…", systemImage: "pencil")
                }
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(actor.name)
        .accessibilityValue(
            actor.speaking ? "speaking"
                : (needsAttention ? "needs approval"
                    : (isOnCall ? "on the call" : (isWorking ? "not on call yet, working" : "not on call yet")))
        )
        .accessibilityHint("Click to focus, Command-click to multi-select")
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}
