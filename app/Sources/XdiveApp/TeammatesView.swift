import AppKit
import ScreenLookMacChrome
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
                    onViewSurface: onViewSurface.map { cb in { actor in
                        hoverGlance.dismissImmediately()
                        cb(actor)
                    }},
                    onViewAllSurfaces: onViewAllSurfaces.map { cb in {
                        hoverGlance.dismissImmediately()
                        cb()
                    }},
                    onDropNote: onDropNote.map { cb in { actor in
                        hoverGlance.dismissImmediately()
                        cb(actor)
                    }},
                    onScrollStart: { hoverGlance.dismissImmediately() }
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
            // Kept up to date here, not set from a hover: a tile that wasn't built again holds what was true when it was.
            .onChange(of: installedHarnesses, initial: true) { _, next in
                hoverGlance.state.installedHarnesses = next
            }
            .onChange(of: loadingHarnesses, initial: true) { _, next in
                hoverGlance.state.loadingHarnesses = next
            }
            .onChange(of: inviteCopied, initial: true) { _, next in
                hoverGlance.state.inviteCopied = next
            }
            .onChange(of: mutedActorIDs, initial: true) { _, next in
                hoverGlance.state.mutedActorIDs = next
            }
            .onChange(of: actors) { _, next in
                if let currentID = hoverGlance.state.actor?.id,
                   let updated = next.first(where: { $0.id == currentID }) {
                    hoverGlance.state.actor = updated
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

/// What one tile shows. A tile is built again only when this changes, so what its menu offers is part of it too.
private struct ActorRow: Identifiable, Equatable {
    var actor: ActorSeen
    var face: String
    var isOnCall: Bool
    var needsAttention: Bool
    var speechLevel: Double
    var selected: Bool
    var targeted: Bool
    var hasAnyTargets: Bool
    var tall: Bool
    var disabled: Bool
    var offers: [Bool]

    var id: String { actor.id }

    static func == (lhs: ActorRow, rhs: ActorRow) -> Bool {
        // The service counts on how long an AI has been quiet with every list it sends. No tile shows it.
        var actor = lhs.actor
        actor.idleSeconds = rhs.actor.idleSeconds
        return actor == rhs.actor && lhs.face == rhs.face && lhs.isOnCall == rhs.isOnCall
            && lhs.needsAttention == rhs.needsAttention && lhs.speechLevel == rhs.speechLevel && lhs.selected == rhs.selected
            && lhs.targeted == rhs.targeted && lhs.hasAnyTargets == rhs.hasAnyTargets && lhs.tall == rhs.tall
            && lhs.disabled == rhs.disabled && lhs.offers == rhs.offers
    }
}

/// What the list keeps while it is open: where each AI sits, the face it was given and how wide its tile is. Nobody changes
/// places or faces under somebody's eyes: a new AI joins at the end, and the list is put in order again when the menu is
/// next opened. No card opens for a tile that is only passing under the pointer.
@MainActor final class ListMemory {
    private var seats: [String: Int] = [:]
    private var faces: [String: String] = [:]
    private var sizes: [String: (row: ActorRow, tile: CGFloat, text: CGFloat)] = [:]
    private var isScrolling = false
    /// The tile the pointer came to while the list was moving.
    private var passing: (id: String, show: () -> Void)?

    func seated(_ actors: [ActorSeen]) -> [ActorSeen] {
        for actor in actors where seats[actor.id] == nil { seats[actor.id] = seats.count }
        return actors.sorted { seats[$0.id, default: 0] < seats[$1.id, default: 0] }
    }

    func faces(for actors: [ActorSeen]) -> [String: String] {
        if actors.contains(where: { faces[$0.id] == nil }) {
            for (id, face) in PopoverView.distinctAvatarKeys(for: actors) where faces[id] == nil { faces[id] = face }
        }
        return faces
    }

    fileprivate func size(of row: ActorRow) -> (tile: CGFloat, text: CGFloat) {
        if let known = sizes[row.id], known.row == row { return (known.tile, known.text) }
        let size = ActorChip.size(of: row)
        sizes[row.id] = (row, size.tile, size.text)
        return size
    }

    func pointer(
        _ inside: Bool,
        on actor: ActorSeen,
        face: String,
        at anchor: ActorHoverAnchorBox,
        tell: @escaping (ActorSeen, String, Bool, CGRect?) -> Void
    ) {
        guard isScrolling else { return tell(actor, face, inside, inside ? anchor.quartzScreenRect() : nil) }
        if inside {
            passing = (actor.id, { tell(actor, face, true, anchor.quartzScreenRect()) })
        } else if passing?.id == actor.id {
            passing = nil
        }
    }

    func scrolling(_ isNow: Bool) {
        isScrolling = isNow
        if !isNow {
            passing?.show()
            passing = nil
        }
    }
}

/// How wide a line of the app's own type is, to the half point, as SwiftUI lays it out.
@MainActor enum TextWidth {
    private static var known: [String: CGFloat] = [:]

    static func of(_ text: String, size: CGFloat, weight: NSFont.Weight) -> CGFloat {
        let key = "\(size) \(weight.rawValue) \(text)"
        if let width = known[key] { return width }
        let width = (text as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: size, weight: weight)]).width
        if known.count > 4000 { known = [:] }
        known[key] = width.rounded(.up)  // whole points, as a screen that is not Retina draws it
        return known[key, default: 0]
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
    var onScrollStart: (() -> Void)? = nil
    @ViewState var memory = ListMemory()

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
        visible.contains { ActiveActors.tileRows(for: $0).title != nil } ? 44 : 28
    }

    private var rows: [ActorRow] {
        let seated = memory.seated(visible)
        let ordered = isLiveDuplex
            ? seated.filter { ActorCapabilities.supportsLiveStream($0) } + seated.filter { !ActorCapabilities.supportsLiveStream($0) }
            : seated
        let faces = memory.faces(for: ordered)
        let tall = stripHeight > 30
        let offers = [hasOpenIn, hasMessage, hasInvite, hasLeave, hasRename, hasViewSurface, hasViewAllSurfaces,
                      onSetRole != nil, onClearRole != nil, onDropNote != nil]
        return ordered.map { actor in
            let isTargeted = targetedActorIDs.contains(actor.id)
            let turnOnlyDisabled = isLiveDuplex && !ActorCapabilities.supportsLiveStream(actor)
            return ActorRow(
                actor: actor,
                face: faces[actor.id] ?? PopoverView.avatarIdentityKey(for: actor),
                isOnCall: ActiveActors.isOnCall(actor, connectedNames: connectedNames),
                needsAttention: attentionActorID == actor.id,
                speechLevel: actor.speaking ? speakingSpeechLevel : 0,
                selected: !turnOnlyDisabled && (isTargeted || focusedActorID == actor.id),
                targeted: !turnOnlyDisabled && isTargeted,
                hasAnyTargets: !targetedActorIDs.isEmpty,
                tall: tall,
                disabled: turnOnlyDisabled,
                offers: offers
            )
        }
    }

    private func chip(_ row: ActorRow) -> some View {
        let actor = row.actor
        return ActorChip(
            actor: actor,
            avatarKey: row.face,
            textWidth: memory.size(of: row).text,
            isOnCall: row.isOnCall,
            speechLevel: row.speechLevel,
            needsAttention: row.needsAttention,
            selected: row.selected,
            targeted: row.targeted,
            hasAnyTargets: row.hasAnyTargets,
            tallTile: row.tall,
            shotStatic: shotStatic,
            onTap: {
                guard !row.disabled else { return }
                onTap(actor)
            },
            onHoverChange: onHoverActor.map { cb in
                { inside, anchor in memory.pointer(inside, on: actor, face: row.face, at: anchor, tell: cb) }
            },
            onToggleTarget: row.disabled ? nil : onToggleTarget.map { cb in { cb(actor) } },
            onClearTargets: onClearTargets,
            onOpenIn: hasOpenIn ? { onOpenIn(actor) } : nil,
            onMessage: hasMessage ? { onMessage(actor) } : nil,
            onInvite: (!row.isOnCall && hasInvite) ? { onInvite(actor) } : nil,
            onLeave: (row.isOnCall && hasLeave) ? { onLeave(actor) } : nil,
            onRename: hasRename ? { onRename(actor) } : nil,
            onSetRole: onSetRole.map { cb in { cb(actor) } },
            onClearRole: (onClearRole != nil && (actor.ephemeralRole?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false))
                ? { onClearRole?(actor) }
                : nil,
            onViewSurface: hasViewSurface ? { onViewSurface?(actor) } : nil,
            onViewAllSurfaces: hasViewAllSurfaces ? { onViewAllSurfaces?() } : nil,
            onDropNote: onDropNote.map { cb in { cb(actor) } }
        )
        .opacity(row.disabled ? 0.42 : 1.0)
    }

    private var chipRow: some View {
        let rowHeight = stripHeight
        return HStack(spacing: ScreenLookControlMetrics.gap) {
            SeenRows(
                rows,
                spacing: ScreenLookControlMetrics.gap,
                length: { memory.size(of: $0).tile },
                onScrolling: { isNow in
                    memory.scrolling(isNow)
                    if isNow { onScrollStart?() }
                },
                content: { chip($0) }
            )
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
    /// How wide its words are. Said from outside, so the list knows every tile's width before it builds one.
    var textWidth: CGFloat = 0
    var isOnCall: Bool = false
    var speechLevel: Double = 0
    var needsAttention = false
    var selected = false
    var targeted = false
    var hasAnyTargets = false
    var tallTile = false
    var shotStatic = false
    var onTap: () -> Void = {}
    var onHoverChange: ((Bool, ActorHoverAnchorBox) -> Void)? = nil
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
    #if DEBUG
    @Environment(\.drawProbe) private var probe
    #endif

    private var isWorking: Bool {
        guard let work = actor.working_on else { return false }
        return !work.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var displayName: String { ActiveActors.shortName(for: actor.name) }
    private var resolvedAvatarKey: String { avatarKey ?? PopoverView.avatarIdentityKey(for: actor) }
    private var resolvedProvider: String? { ActiveActors.provider(for: actor) }
    private var actorStatus: ActorAvatarStatus {
        ActiveActors.status(for: actor, needsAttention: needsAttention)
    }

    static func size(of row: ActorRow) -> (tile: CGFloat, text: CGFloat) {
        let actor = row.actor
        let brands = ActiveActors.harnessAndModel(for: actor)
        let icons = ActorIdentityStack(
            actorId: row.face,
            size: row.tall ? 20 : 22,
            status: ActiveActors.status(for: actor, needsAttention: row.needsAttention),
            provider: ActiveActors.provider(for: actor),
            harness: brands.harness,
            model: brands.model
        ).totalWidth
        let (label, title) = ActiveActors.tileRows(for: actor)
        let isRaised = row.selected || actor.speaking || row.needsAttention || row.isOnCall
        let name = label.map { TextWidth.of($0, size: 11.5, weight: isRaised ? .semibold : .medium) }
        if row.tall {
            let wanted = max(icons + (name.map { 6 + $0 } ?? 0), title.map { TextWidth.of($0, size: 10, weight: .regular) } ?? 0)
            let text = min(164, max(104, wanted))
            return (text + 16, text)
        }
        guard let name else { return (icons + 6, 0) }
        let text = min(110, name)
        return (icons + 6 + text + 12, text)
    }

    var body: some View {
        #if DEBUG
        probe?.built.append(actor.id)
        probe?.places[actor.id] = { [hoverAnchor] in hoverAnchor.quartzScreenRect() }
        #endif
        let isRaised = selected || actor.speaking || needsAttention || isOnCall
        let hm = ActiveActors.harnessAndModel(for: actor)
        let (chipLabel, sessionTitle) = ActiveActors.tileRows(for: actor)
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
                    .frame(width: textWidth, alignment: .leading)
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
                            .frame(width: textWidth, alignment: .leading)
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
            onHoverChange?(isInside, hoverAnchor)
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
