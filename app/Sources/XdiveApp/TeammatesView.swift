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
    /// The person's order and groups, and every way to change them.
    @ObservedObject var list: AIList
    /// Everybody who waits for the person.
    var needing: Set<String> = []
    /// Set while all rooms are shown: each AI says which one it is in.
    var rooms: [String: RoomSummary] = [:]
    /// Only some are shown, so a group without any of them isn't.
    var isFiltered = false
    var onGoToRoom: ((RoomSummary) -> Void)? = nil
    var onMessageSeveral: (([ActorSeen]) -> Void)? = nil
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
    @ViewState private var memory = ListMemory()
    @Environment(\.popoverShotStatic) private var shotStatic

    @MainActor init(
        actors: [ActorSeen],
        list: AIList? = nil,
        needing: Set<String> = [],
        rooms: [String: RoomSummary] = [:],
        isFiltered: Bool = false,
        onGoToRoom: ((RoomSummary) -> Void)? = nil,
        onMessageSeveral: (([ActorSeen]) -> Void)? = nil,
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
        _list = ObservedObject(wrappedValue: list ?? AIList())
        self.needing = needing
        self.rooms = rooms
        self.isFiltered = isFiltered
        self.onGoToRoom = onGoToRoom
        self.onMessageSeveral = onMessageSeveral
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
        if !current.visible.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                if let step = list.theirStep {
                    TheirStepLine(says: step.says) { list.undoTheirStep() }.transition(.opacity)
                }
                arranged(current)
            }
            .onChange(of: current.visible, initial: true) { _, next in list.know(memory.seated(next)) }
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Active agents")
        }
    }

    private var everybodyWaiting: Set<String> { needing.union(attentionActorID.map { [$0] } ?? []) }

    /// The strip, or the whole list or something to choose from in the same place.
    @ViewBuilder
    private func arranged(_ current: ActiveActors.Strip) -> some View {
        let seated = memory.seated(current.visible)
        if let fitting = list.fitting {
            AIFitting(list: list, fitting: fitting, ais: AIList.keyed(seated), faces: memory.faces(for: seated)).transition(.opacity)
        } else if list.isWhole {
            AIWholeList(
                list: list, ais: AIList.keyed(seated), faces: memory.faces(for: seated), needing: everybodyWaiting,
                rooms: rooms, hidesEmpty: isFiltered, onMessage: onMessageSeveral, onRename: onRename, onGoToRoom: onGoToRoom
            )
            .transition(.opacity)
        } else {
            HStack(spacing: ScreenLookControlMetrics.gap) {
                WholeListButton(list: list)
                stripWithCards(current)
            }
        }
    }

    private func stripWithCards(_ current: ActiveActors.Strip) -> some View {
        let activeSpeechLevel = current.visible.contains(where: \.speaking) ? speechLevel : 0
        return VStack(alignment: .leading, spacing: 8) {
                TeammatesScrollStripView(
                    list: list,
                    drag: list.inStrip,
                    arrangement: list.arrangement,
                    naming: list.naming,
                    needing: everybodyWaiting,
                    rooms: rooms,
                    isFiltered: isFiltered,
                    onGoToRoom: onGoToRoom,
                    memory: memory,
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
    }
}

/// What one tile shows. A tile is built again only when this changes, so what its menu offers is part of it too.
struct ActorRow: Identifiable, Equatable {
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
    /// Where it is in the person's list, which groups it can go to, and the room when all are shown.
    var place = ListRow(id: "", isGroup: false)
    var choices: [GroupChoice] = []
    var room: RoomSummary? = nil

    var id: String { actor.id }

    static func == (lhs: ActorRow, rhs: ActorRow) -> Bool {
        // The service counts on how long an AI has been quiet with every list it sends. No tile shows it.
        var actor = lhs.actor
        actor.idleSeconds = rhs.actor.idleSeconds
        return actor == rhs.actor && lhs.face == rhs.face && lhs.isOnCall == rhs.isOnCall
            && lhs.needsAttention == rhs.needsAttention && lhs.speechLevel == rhs.speechLevel && lhs.selected == rhs.selected
            && lhs.targeted == rhs.targeted && lhs.hasAnyTargets == rhs.hasAnyTargets && lhs.tall == rhs.tall
            && lhs.disabled == rhs.disabled && lhs.offers == rhs.offers
            && lhs.place == rhs.place && lhs.choices == rhs.choices && lhs.room == rhs.room
    }
}

/// One tile of the strip.
private struct StripTile: Identifiable, Equatable {
    enum Kind: Equatable {
        case ai(ActorRow)
        case group(GroupInside, faces: [String], words: CGFloat, isNaming: Bool, choices: [GroupChoice])
        case end
    }

    let id: String
    let kind: Kind
    var length: CGFloat
    /// The room above it, where the ground of a group looks out. A tile is only built again when its value changes, so this is part of it.
    let edge: CGFloat
    /// Something is held over it and would make a group with it, or go in.
    var isLit = false
    /// Only its place: it is in the air.
    var isHeld = false

    /// Where a ground starts or ends. A place that is only kept has none.
    var ground: GroundMark? {
        switch kind {
        case .group(let group, _, _, _, _) where group.isOpen && !isHeld: return .start(group)
        case .end: return .end(String(id.dropFirst(AIListItem.endMark.count)))
        default: return nil
        }
    }
}

/// What the list keeps while it is open: where each AI sits, the face it was given and how wide its tile is. Nobody changes
/// places or faces under somebody's eyes: a new AI joins at the end, and those nobody placed are put in order again when the
/// menu is next opened. No card opens for a tile that is only passing under the pointer.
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

    /// Nor for one that is dragged, or passed while something is.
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
    var list = AIList()
    /// Handed on: only `StripInMotion` watches it, so that a drag draws nothing here again.
    var drag = ReorderDrag<String>()
    var arrangement = AIArrangement()
    var naming: String? = nil
    var needing: Set<String> = []
    var rooms: [String: RoomSummary] = [:]
    var isFiltered = false
    var onGoToRoom: ((RoomSummary) -> Void)? = nil
    var memory = ListMemory()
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

    static func == (lhs: TeammatesScrollStripView, rhs: TeammatesScrollStripView) -> Bool {
        lhs.visible == rhs.visible
            && lhs.arrangement == rhs.arrangement
            && lhs.naming == rhs.naming
            && lhs.needing == rhs.needing
            && lhs.rooms == rhs.rooms
            && lhs.isFiltered == rhs.isFiltered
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

    /// Tiles have a second line as soon as one of them has something to say there.
    private var isTall: Bool {
        !rooms.isEmpty || arrangement.rows.contains(where: \.isGroup) || visible.contains { ActiveActors.tileRows(for: $0).title != nil }
    }

    private var tileHeight: CGFloat { isTall ? 44 : 28 }

    /// Where there are groups, an open one's ground looks out above and below its members.
    private var groundEdge: CGFloat { arrangement.rows.contains(where: \.isGroup) ? Theme.Space.s4 : 0 }

    private var stripHeight: CGFloat { tileHeight + 2 * groundEdge }

    private var items: [AIListItem] {
        AIListItem.all(
            arrangement, ais: AIList.keyed(memory.seated(visible)), needing: needing, hidesEmpty: isFiltered
        )
    }

    private func tiles(_ items: [AIListItem]) -> [StripTile] {
        let faces = memory.faces(for: memory.seated(visible))
        let offers = [hasOpenIn, hasMessage, hasInvite, hasLeave, hasRename, hasViewSurface, hasViewAllSurfaces,
                      onSetRole != nil, onClearRole != nil, onDropNote != nil]
        let groups = list.groups, edge = groundEdge
        func face(_ actor: ActorSeen) -> String { faces[actor.id] ?? PopoverView.avatarIdentityKey(for: actor) }
        return items.compactMap { item in
            switch item {
            case .ai(let key, let actor, let place):
                var row = row(of: actor, face: face(actor), offers: offers)
                row.place = place
                row.choices = list.choices(for: place, of: groups)
                row.room = rooms[actor.roomID ?? "main"]
                return StripTile(id: key, kind: .ai(row), length: memory.size(of: row).tile, edge: edge)
            case .group(let group):
                let size = groupSize(group, isOpen: group.isOpen)
                let kind = StripTile.Kind.group(
                    group, faces: group.members.prefix(3).map(face), words: size.words, isNaming: naming == group.row.id, choices: list.choices(for: group.row, of: groups)
                )
                return StripTile(id: group.row.id, kind: kind, length: size.tile, edge: edge)
            case .end: return StripTile(id: item.id, kind: .end, length: 0, edge: edge)
            case .offer: return nil
            }
        }
    }

    private func groupSize(_ group: GroupInside, isOpen: Bool) -> (tile: CGFloat, words: CGFloat) {
        let rows = MacLook.current.rows(GroupTileLook.self)
        let helpers = list.helpers(of: group.row)
        let name = TextWidth.of(helpers?.starter ?? list.name(of: group.row), size: CGFloat(rows.name.size), weight: .semibold) + (group.row.isPinned ? ActorChip.pinWidth : 0)
        let count = TextWidth.of(helpers?.says ?? "\(group.members.count)", size: CGFloat(rows.count.size), weight: .medium)
        let isNaming = naming == group.row.id
        let size = rows.width(name: isNaming ? rows.maximumWords : Double(name), count: Double(count), faces: group.members.count, hasIcon: group.row.icon != nil, isOpen: isOpen)
        return (CGFloat(size.tile), CGFloat(size.words))
    }

    private func dragRows(_ items: [AIListItem], _ tiles: [StripTile]) -> [ReorderRow<String>] {
        zip(items, tiles).map { item, tile in
            var inTheAir: CGFloat?
            if case .group(let group) = item { inTheAir = groupSize(group, isOpen: false).tile }
            return item.forDragging(length: tile.length, inTheAir: inTheAir)
        }
    }

    private func row(of actor: ActorSeen, face: String, offers: [Bool]) -> ActorRow {
        let isTargeted = targetedActorIDs.contains(actor.id)
        let turnOnlyDisabled = isLiveDuplex && !ActorCapabilities.supportsLiveStream(actor)
        return ActorRow(
            actor: actor,
            face: face,
            isOnCall: ActiveActors.isOnCall(actor, connectedNames: connectedNames),
            needsAttention: needing.contains(actor.id),
            speechLevel: actor.speaking ? speakingSpeechLevel : 0,
            selected: !turnOnlyDisabled && (isTargeted || focusedActorID == actor.id),
            targeted: !turnOnlyDisabled && isTargeted,
            hasAnyTargets: !targetedActorIDs.isEmpty,
            tall: isTall,
            disabled: turnOnlyDisabled,
            offers: offers
        )
    }

    @ViewBuilder
    private func tile(_ tile: StripTile) -> some View {
        Group {
            if tile.isHeld { KeptPlace(cornerRadius: Theme.Radius.card).frame(width: tile.length, height: tileHeight) } else { content(of: tile) }
        }
        .padding(.top, tile.edge)
    }

    @ViewBuilder
    private func content(of tile: StripTile) -> some View {
        switch tile.kind {
        case .ai(let row): chip(row).overlay { if tile.isLit { LitRing(tint: list.nextColour.map { Theme.color(hex: $0) }) } }
        case .group(let group, let faces, let words, let isNaming, let choices):
            AIGroupChip(list: list, group: group, faces: faces, words: words, isNaming: isNaming, choices: choices, isLit: tile.isLit, shotStatic: shotStatic)
        case .end: Color.clear.frame(width: 0, height: tileHeight)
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
            row: row,
            list: list,
            onGoToRoom: onGoToRoom,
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

    /// A group in the air is folded, whatever it was.
    private func inTheAir(_ one: StripTile) -> StripTile {
        guard case .group(let group, let faces, _, let isNaming, let choices) = one.kind, group.isOpen else { return one }
        let folded = GroupInside(row: group.row, members: group.members, needs: group.needs, isOpen: false, depth: group.depth)
        let size = groupSize(folded, isOpen: false)
        return StripTile(id: one.id, kind: .group(folded, faces: faces, words: size.words, isNaming: isNaming, choices: choices), length: size.tile, edge: one.edge)
    }

    @ViewBuilder private var overflow: some View {
        if overflowCount > 0 {
            Text("+\(overflowCount)")
                .font(.system(size: 11, weight: .medium).monospacedDigit())
                .foregroundStyle(P.ink2)
                .padding(.horizontal, 7)
                .frame(height: tileHeight)
                .glassControlFace(elevated: false, cornerRadius: Theme.Radius.button)
                .xdiveTooltip("\(overflowCount) more active agents", visibleTriggerLabel: "+\(overflowCount)")
        }
    }

    var body: some View {
        let rowHeight = stripHeight
        let items = items, tiles = tiles(items)
        let row = HStack(spacing: ScreenLookControlMetrics.gap) {
            StripInMotion(drag: drag, memory: memory, tiles: tiles, resting: dragRows(items, tiles), shotStatic: shotStatic, onScrollStart: onScrollStart) { tile($0) }
            overflow
        }
        .padding(.trailing, 14)
        .frame(height: rowHeight)
        Group {
            if shotStatic {
                // ImageRenderer skips AppKit-backed NSScrollView; mirror the exact
                // horizontal scroll viewport so static PNG captures show every chip & fade.
                Color.clear
                    .frame(maxWidth: .infinity)
                    .frame(height: rowHeight)
                    .overlay(alignment: .leading) { row.fixedSize(horizontal: true, vertical: false) }
                    .clipped()
            } else {
                ScrollView(.horizontal, showsIndicators: false) { row }
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .frame(height: rowHeight)
        .mask(trailingFadeMask)
        .overlay(alignment: .topLeading) {
            ReorderFloat(drag, axis: .horizontal) { id in
                if let one = tiles.first(where: { $0.id == id }) { tile(inTheAir(one)) }
            }
        }
    }
}

/// The tiles in their order, or making room for the one in the air.
private struct StripInMotion<Tile: View>: View {
    @ObservedObject var drag: ReorderDrag<String>
    let memory: ListMemory
    let tiles: [StripTile]
    let resting: [ReorderRow<String>]
    let shotStatic: Bool
    let onScrollStart: (() -> Void)?
    @ViewBuilder let tile: (StripTile) -> Tile

    private var shown: [StripTile] {
        guard let now = drag.now else { return tiles }
        let around = ReorderDrag.around(now, tiles: tiles, rows: resting)
        return around.tiles.map { one in
            var one = one
            if around.held.contains(one.id) {
                one.isHeld = true
                if one.id == now.id { one.length = now.length }
            }
            one.isLit = now.lit == one.id
            return one
        }
    }

    var body: some View {
        let shown = shown
        SeenRows(
            shown,
            spacing: ScreenLookControlMetrics.gap,
            length: { $0.length },
            keepsPlace: drag.now == nil,
            comes: .opacity.combined(with: .offset(x: -Theme.Space.s16)),
            onScrolling: { isNow in
                memory.scrolling(isNow)
                if isNow { onScrollStart?() }
            },
            under: { places in
                GroupGrounds(spans: GroupGrounds.spans(shown.map(\.ground), places: places, lit: drag.now?.lit), axis: .horizontal)
            },
            content: tile
        )
        .background {
            if !shotStatic {
                ReorderSight(drag, axis: .horizontal, rows: resting, spacing: ScreenLookControlMetrics.gap) {
                    memory.scrolling(true)
                    onScrollStart?()
                }
            }
        }
        .onChange(of: drag.now == nil) { _, isOver in if isOver { memory.scrolling(false) } }
    }
}

/// Around an AI that something is held over: the two are about to be a group.
private struct LitRing: View {
    let tint: Color?

    var body: some View {
        GroupGround(tint: tint, isLit: true).padding(-3).allowsHitTesting(false)
    }
}

/// A group in the strip. A click opens it beside itself, another one folds it.
private struct AIGroupChip: View {
    let list: AIList
    let group: GroupInside
    let faces: [String]
    let words: CGFloat
    let isNaming: Bool
    let choices: [GroupChoice]
    let isLit: Bool
    let shotStatic: Bool
    @ViewState private var hovered = false
    #if DEBUG
    @Environment(\.drawProbe) private var probe
    #endif

    var body: some View {
        let name = list.name(of: group.row)
        let helpers = list.helpers(of: group.row)
        #if DEBUG
        probe?.built.append(group.row.id)
        #endif
        return Button { list.fold(group.row.id, group.isOpen) } label: {
            GroupTile(
                count: group.members.count, says: helpers?.says, icon: group.row.icon, tint: group.tint, needs: group.needs, isOpen: group.isOpen, isLit: isLit,
                hovered: hovered, words: words
            ) { index in
                ActorIdentityStack(actorId: faces.indices.contains(index) ? faces[index] : "", size: 26, showsLogos: false)
            } name: {
                HStack(spacing: Theme.Space.s4) {
                    if isNaming { GroupNameField(list, id: group.row.id, name: name) } else { Text(helpers?.starter ?? name) }
                    if group.row.isPinned { PinMark() }
                }
            }
        }
        .buttonStyle(TactilePressStyle())
        .overlay(alignment: .topTrailing) {
            if hovered, !isNaming, !shotStatic { MoreButton(name: name) { menu }.padding(3) }
        }
        .onHover { hovered = $0 }
        .contextMenu { menu }
        .accessibilityElement(children: isNaming ? .contain : .ignore)
        .accessibilityLabel(name)
        .accessibilityValue("\(group.members.count) AIs, \(group.isOpen ? "open" : "folded")\(group.needs ? ", one needs you" : "")")
        .accessibilityAddTraits(.isButton)
        .accessibilityAction { list.fold(group.row.id, group.isOpen) }
        .accessibilityActions { AIListActions(list: list, row: group.row) }
    }

    private var menu: some View { AIListMenu(list, group.row, groups: choices) }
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
    var row: ActorRow
    let list: AIList
    var onGoToRoom: ((RoomSummary) -> Void)? = nil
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

    /// What the pin takes beside a name.
    static let pinWidth: CGFloat = 13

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
        let pin = row.place.isPinned ? pinWidth : 0
        let name = label.map { TextWidth.of($0, size: 11.5, weight: isRaised ? .semibold : .medium) + pin }
        if row.tall {
            let wanted = max(icons + (name.map { 6 + $0 } ?? 0), secondLine(title, room: row.room))
            let text = min(164, max(104, wanted))
            return (text + 16, text)
        }
        guard let name else { return (icons + 6, 0) }
        let text = min(110, name)
        return (icons + 6 + text + 12, text)
    }

    private static func secondLine(_ title: String?, room: RoomSummary?) -> CGFloat {
        let words = [room?.name, title].compactMap { $0 }
        return words.reduce(0) { $0 + TextWidth.of($1, size: 10, weight: .regular) } + CGFloat(max(0, words.count - 1)) * Theme.Space.s6
    }

    /// The room when all are shown, and what the chat is called.
    @ViewBuilder
    private func secondLine(_ title: String?) -> some View {
        if row.room != nil || title != nil {
            HStack(spacing: Theme.Space.s6) {
                if let room = row.room { RoomLink(name: room.name) { onGoToRoom?(room) }.layoutPriority(1) }
                if let title { Text(title).foregroundStyle(P.ink2) }
            }
            .font(.system(size: 10, weight: .regular))
            .lineLimit(1)
            .truncationMode(.tail)
        }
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
                            if row.place.isPinned { PinMark() }
                        }

                        secondLine(sessionTitle)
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

                        HStack(spacing: Theme.Space.s4) {
                            Text(label)
                                .font(.system(size: 11.5, weight: isRaised ? .semibold : .medium))
                                .foregroundStyle(isRaised ? P.ink : P.ink2)
                                .lineLimit(1)
                                .truncationMode(.tail)
                            if row.place.isPinned { PinMark() }
                        }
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
        .overlay(alignment: .topTrailing) {
            if hovered, !shotStatic { MoreButton(name: displayName) { menu }.padding(3) }
        }
        .onHover { isInside in
            hovered = isInside
            onHoverChange?(isInside, hoverAnchor)
        }
        .contextMenu { menu }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(actor.name)
        .accessibilityValue(
            actor.speaking ? "speaking"
                : (needsAttention ? "needs approval"
                    : (isOnCall ? "on the call" : (isWorking ? "not on call yet, working" : "not on call yet")))
        )
        .accessibilityHint("Click to focus, Command-click to multi-select")
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityActions { AIListActions(list: list, row: row.place) }
    }

    @ViewBuilder private var menu: some View {
        AIListMenu(list, row.place, groups: row.choices)
        Divider()
        actions
    }

    @ViewBuilder private var actions: some View {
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
}
