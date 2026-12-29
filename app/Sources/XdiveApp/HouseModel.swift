import CoreGraphics
import Foundation
import XdiveClient
import XdiveCore

// Pure data & layout model for the optional House popover look.
// Truth rule: a window is open only while somebody inside really works right now,
// using the exact same status as AIRooms, AIRoomsRow, and ActiveActors.

/// Pure geometric numbers shared identically by `HouseView` and `HouseTests`.
enum HouseLayout {
    // Matches cropped house-roof.png (1320 x 302) with full chimneys and turret finial.
    static let roofAspect: CGFloat = 302.0 / 1320.0
    static let streetAspect: CGFloat = 230.0 / 1320.0
    static let floorWallHorizontalInset: CGFloat = 0.088 // clears left/right corner stones
    static let windowRoomAspect: CGFloat = 368.0 / 420.0
    static let sillAspect: CGFloat = 240.0 / 360.0
    /// At rest, if another floor lies below the last whole floor, show at most this thin top-edge strip.
    static let maxPeekStrip: CGFloat = 14
    static let minPeekStrip: CGFloat = 6

    struct VisibleSlice: Equatable {
        let height: CGFloat
        let wholeFloors: Int
        let peek: CGFloat
        let isClipped: Bool
    }

    static func roofHeight(width: CGFloat) -> CGFloat {
        min(96, (width * roofAspect * 0.72).rounded(.up))
    }

    static func streetHeight(width: CGFloat) -> CGFloat {
        min(52, max(42, (width * streetAspect * 0.50).rounded(.up)))
    }

    static func workingGap(cols: Int) -> CGFloat {
        cols >= 4 ? 8 : cols == 3 ? 10 : 14
    }

    static func restingGap(cols: Int) -> CGFloat {
        cols >= 5 ? 6 : 8
    }

    static func workingWindowWidth(width: CGFloat, cols: Int) -> CGFloat {
        let usable = width * (1.0 - 2.0 * floorWallHorizontalInset)
        let gap = workingGap(cols: cols)
        let maxFit = ((usable - CGFloat(max(0, cols - 1)) * gap) / CGFloat(max(1, cols))).rounded(.down)
        let cap: CGFloat = cols >= 5 ? 116 : cols == 4 ? 124 : cols == 3 ? 156 : 190
        return max(74, min(maxFit, cap))
    }

    static func restingWindowWidth(width: CGFloat, cols: Int) -> CGFloat {
        let usable = width * (1.0 - 2.0 * floorWallHorizontalInset)
        let gap = restingGap(cols: cols)
        let maxFit = ((usable - CGFloat(max(0, cols - 1)) * gap) / CGFloat(max(1, cols))).rounded(.down)
        let cap: CGFloat = cols >= 5 ? 84 : cols == 4 ? 92 : 104
        return max(60, min(maxFit, cap))
    }

    static func floorHeight(
        kind: HouseFloor.Kind,
        width: CGFloat,
        workingCols: Int,
        restingCols: Int,
        isGround: Bool
    ) -> CGFloat {
        switch kind {
        case .working:
            let winW = workingWindowWidth(width: width, cols: workingCols)
            let winH = (winW * windowRoomAspect).rounded(.up)
            let textH: CGFloat = 30
            let verticalPad: CGFloat = isGround ? 12 : 12
            return max(106, winH + textH + verticalPad)
        case .resting:
            let winW = restingWindowWidth(width: width, cols: restingCols)
            let winH = (winW * sillAspect).rounded(.up)
            let textH: CGFloat = 16
            return max(72, winH + textH + 12)
        }
    }

    static func questionRowHeight(hasSummary: Bool) -> CGFloat {
        hasSummary ? 48 : 34
    }

    /// Estimates the pinned bottom pavement / question-strip height cleanly.
    static func pavementHeight(width: CGFloat, askingSummaries: [Bool], hasExtra: Bool) -> CGFloat {
        let base = streetHeight(width: width)
        guard !askingSummaries.isEmpty else { return base }
        let rows = askingSummaries.prefix(HouseScene.maxShownQuestions)
        let rowsH = rows.reduce(CGFloat(0)) { $0 + questionRowHeight(hasSummary: $1) }
        let dividers = CGFloat(max(0, rows.count - 1)) * 5.5
        let extraH: CGFloat = hasExtra ? 22 : 0
        let chrome: CGFloat = 14 + 6 // sheet vertical padding + bottom margin
        return max(base, rowsH + dividers + extraH + chrome)
    }

    /// Snaps the visible scrolling area to whole floors plus at most a thin top-edge peek strip (`<= 14 pt`).
    /// Never cuts a floor through the middle of its windows or heads.
    static func visibleFloorsSlice(floorHeights: [CGFloat], maxHeight: CGFloat) -> VisibleSlice {
        guard !floorHeights.isEmpty else {
            return VisibleSlice(height: 0, wholeFloors: 0, peek: 0, isClipped: false)
        }
        let total = floorHeights.reduce(0, +)
        if total <= maxHeight {
            return VisibleSlice(height: total, wholeFloors: floorHeights.count, peek: 0, isClipped: false)
        }
        var used: CGFloat = 0
        var whole = 0
        for h in floorHeights {
            if used + h <= maxHeight {
                used += h
                whole += 1
            } else {
                break
            }
        }
        // Always ensure at least the first floor fits whole when there is room.
        if whole == 0 {
            let clamped = min(floorHeights[0], max(0, maxHeight))
            return VisibleSlice(height: clamped, wholeFloors: 0, peek: 0, isClipped: true)
        }
        let leftover = max(0, maxHeight - used)
        let hasMore = whole < floorHeights.count
        let peek: CGFloat = hasMore && leftover >= minPeekStrip ? min(maxPeekStrip, leftover) : 0
        return VisibleSlice(height: used + peek, wholeFloors: whole, peek: peek, isClipped: hasMore)
    }
}

/// Room definitions loaded from `Resources/House/house-rooms.json` (never hardcoded by group name).
struct HouseRoomCatalog: Decodable, Equatable, Sendable {
    struct Room: Decodable, Equatable, Sendable, Identifiable {
        let id: String
        let image: String
        /// Normalized `[x, y, width, height]` inside the painted window frame where faces stand behind the sill.
        let opening: [Double]
        /// Horizontal center (`0...1`) inside the opening that leaves the room's props clear.
        let focus_x: Double

        var openingRect: CGRect {
            guard opening.count == 4 else { return CGRect(x: 0.135, y: 0.10, width: 0.73, height: 0.805) }
            return CGRect(x: opening[0], y: opening[1], width: opening[2], height: opening[3])
        }
    }

    let schema: String
    let default_room: String
    let sill_asleep: String
    let sill_opening: [Double]
    let rooms: [Room]
    let assignments: [String: String]

    static let fallback = HouseRoomCatalog(
        schema: "xdive.house-rooms.v1",
        default_room: "room-desk",
        sill_asleep: "sill-asleep",
        sill_opening: [0.10, 0.14, 0.80, 0.66],
        rooms: [
            Room(id: "room-film", image: "room-film", opening: [0.135, 0.10, 0.73, 0.805], focus_x: 0.56),
            Room(id: "room-garden", image: "room-garden", opening: [0.135, 0.10, 0.73, 0.805], focus_x: 0.46),
            Room(id: "room-court", image: "room-court", opening: [0.135, 0.10, 0.73, 0.805], focus_x: 0.46),
            Room(id: "room-engine", image: "room-engine", opening: [0.135, 0.10, 0.73, 0.805], focus_x: 0.38),
            Room(id: "room-kitchen", image: "room-kitchen", opening: [0.135, 0.10, 0.73, 0.805], focus_x: 0.40),
            Room(id: "room-desk", image: "room-desk", opening: [0.135, 0.10, 0.73, 0.805], focus_x: 0.38),
        ],
        assignments: [:]
    )

    static let shared: HouseRoomCatalog = {
        guard let url = Bundle.xdiveApp.file("house-rooms.json", in: HouseAssets.folder),
              let data = try? Data(contentsOf: url),
              let decoded = try? JSONDecoder().decode(HouseRoomCatalog.self, from: data),
              !decoded.rooms.isEmpty else {
            return .fallback
        }
        return decoded
    }()

    var sillOpeningRect: CGRect {
        guard sill_opening.count == 4 else { return CGRect(x: 0.10, y: 0.14, width: 0.80, height: 0.66) }
        return CGRect(x: sill_opening[0], y: sill_opening[1], width: sill_opening[2], height: sill_opening[3])
    }

    /// Stable deterministic room selection for any group or AI key.
    /// Reads explicit mapping from `house-rooms.json` first, otherwise FNV-1a 64-bit hash.
    func room(for key: String) -> Room {
        let normalized = key.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if let assigned = assignments[normalized],
           let match = rooms.first(where: { $0.id == assigned }) {
            return match
        }
        guard !rooms.isEmpty else { return Self.fallback.rooms[0] }
        let index = Int(Self.stableHash(normalized) % UInt64(rooms.count))
        return rooms[index]
    }

    /// Cross-launch, cross-machine stable FNV-1a 64-bit hash.
    static func stableHash(_ text: String) -> UInt64 {
        var hash: UInt64 = 14_695_981_039_346_656_037
        for byte in text.utf8 {
            hash ^= UInt64(byte)
            hash &*= 1_099_511_628_211
        }
        return hash
    }
}

/// One window slot on the house facade.
enum HouseSlot: Identifiable, Equatable {
    case ai(AIInList, room: HouseRoomCatalog.Room, isWorking: Bool)
    case group(AIGroupHere, room: HouseRoomCatalog.Room, workingCount: Int, faces: [AIInList])

    var id: String {
        switch self {
        case .ai(let ai, _, _): return "ai:\(ai.id)"
        case .group(let group, _, _, _): return "group:\(group.id)"
        }
    }

    var isOpen: Bool {
        switch self {
        case .ai(_, _, let isWorking): return isWorking
        case .group(_, _, let workingCount, _): return workingCount > 0
        }
    }

    /// Plain VoiceOver label in the exact form `"name, what they do"` (plus `", needs you"` when needing).
    var accessibilitySummary: String {
        switch self {
        case .ai(let ai, _, let isWorking):
            let what = ai.question?.displayQuestion ?? ai.title ?? (isWorking ? "Working" : "Resting")
            var parts = [ai.name, what]
            if ai.needs { parts.append("needs you") }
            return parts.joined(separator: ", ")
        case .group(let group, _, let workingCount, _):
            var parts = [group.name]
            if workingCount > 1 {
                parts.append("\(workingCount) at work")
            } else if workingCount == 1 {
                parts.append("Working")
            } else if group.everybody.isEmpty {
                parts.append("Empty")
            } else {
                parts.append("Resting")
            }
            if group.everybody.contains(where: \.needs) {
                parts.append("needs you")
            }
            return parts.joined(separator: ", ")
        }
    }
}

/// One horizontal floor of windows on the building.
struct HouseFloor: Identifiable, Equatable {
    enum Kind: Equatable {
        case resting
        case working
    }

    let id: String
    let kind: Kind
    let slots: [HouseSlot]
    /// True only on the bottom-most floor resting directly on the street pavement.
    let isGround: Bool
}

/// Complete, pure snapshot of who stands on the pavement, who works in open windows,
/// and who rests at smaller drawn-curtain windows below.
struct HouseScene: Equatable {
    static let maxShownQuestions = 3

    /// AIs waiting on the pavement in front, longest-waiting first.
    let needing: [AIInList]
    /// Working windows (open painted rooms), chunked into whole floors.
    let workingSlots: [HouseSlot]
    /// Resting windows (smaller drawn curtains), chunked into whole floors below working.
    let restingSlots: [HouseSlot]
    /// Whole floors arranged top-to-bottom: awake working floors FIRST, resting floors below.
    let floors: [HouseFloor]
    let workingPerFloor: Int
    let restingPerFloor: Int
    /// Non-nil when inside a group.
    let openGroup: AIGroupHere?

    var extraAskingCount: Int { max(0, needing.count - Self.maxShownQuestions) }

    /// Exact truth check: returns true only when an AI really works or speaks right now,
    /// matching `ActiveActors.status(for:)` and `AIInList.rests`.
    static func isWorking(_ ai: AIInList) -> Bool {
        if ai.needs { return false }
        if ai.actor.rests == true && !ai.actor.speaking && !ai.hears { return false }
        if ai.actor.atWork == false && !ai.actor.speaking { return false }
        if ai.actor.activity?.outcome != nil && !ai.actor.speaking { return false }
        let status = ActiveActors.status(for: ai.actor, needsAttention: ai.needs)
        return status == .working || status == .speaking
    }

    /// Column rule based strictly on **awake** working windows (resting ones have small windows of their own):
    /// - 1 or 2 awake: 2 big windows on a floor
    /// - 3 to 18 awake: 3 windows on a floor (4 in wide 700-point window)
    /// - 19 or more awake: 4 windows on a floor (5 in wide 700-point window)
    static func columns(for width: CGFloat, awakeCount: Int) -> (working: Int, resting: Int) {
        let isWide = width >= 660
        let working: Int
        if awakeCount >= 19 {
            working = isWide ? 5 : 4
        } else if awakeCount >= 3 {
            working = isWide ? 4 : 3
        } else {
            working = 2
        }
        let resting = min(max(3, working), isWide ? 6 : 5)
        return (working: working, resting: resting)
    }

    /// Builds a `HouseScene` from the same `[AIThing]` hierarchy `AIRooms` uses.
    static func build(
        things: [AIThing],
        openGroup: AIGroupHere?,
        width: CGFloat,
        catalog: HouseRoomCatalog = .shared
    ) -> HouseScene {
        let activeThings = openGroup?.things ?? things

        // 1. Pavement: everyone who needs the person right now, longest-waiting first.
        var seenNeeding = Set<String>()
        var needing: [AIInList] = []
        let scope = openGroup?.everybody ?? things.flatMap(\.everybody)
        for ai in scope where ai.needs && seenNeeding.insert(ai.key).inserted {
            needing.append(ai)
        }
        needing.sort { lhs, rhs in
            let lDate = parsedDate(lhs.question?.createdAt)
            let rDate = parsedDate(rhs.question?.createdAt)
            switch (lDate, rDate) {
            case (let l?, let r?):
                if l != r { return l < r } // earlier timestamp = waited longest
            case (_?, nil):
                return true
            case (nil, _?):
                return false
            case (nil, nil):
                break
            }
            return lhs.id < rhs.id
        }

        // 2. Partition windows into working (open painted room) and resting (drawn curtain).
        var working: [HouseSlot] = []
        var resting: [HouseSlot] = []

        for thing in activeThings {
            switch thing {
            case .ai(let ai):
                if ai.needs { continue }
                let room = catalog.room(for: ai.key)
                let works = isWorking(ai)
                let slot = HouseSlot.ai(ai, room: room, isWorking: works)
                if works {
                    working.append(slot)
                } else {
                    resting.append(slot)
                }
            case .group(let group):
                let room = catalog.room(for: group.id)
                let members = group.everybody.filter { !$0.needs }
                let workingMembers = members.filter { isWorking($0) }
                let restingMembers = members.filter { !isWorking($0) }
                let workingCount = workingMembers.count
                let orderedFaces = Array((workingMembers + restingMembers).prefix(3))
                let slot = HouseSlot.group(group, room: room, workingCount: workingCount, faces: orderedFaces)
                if workingCount > 0 {
                    working.append(slot)
                } else {
                    resting.append(slot)
                }
            }
        }

        // Count ONLY awake working windows when picking column density.
        let cols = columns(for: width, awakeCount: working.count)

        // 3. Build whole floors: awake working floors FIRST (right under the roof when opened),
        // resting floors below (found by scrolling). VoiceOver still reads needs -> working -> resting.
        var floors: [HouseFloor] = []
        let workingChunks = chunk(working, size: cols.working)
        let restingChunks = chunk(resting, size: cols.resting)
        for (idx, chunkSlots) in workingChunks.enumerated() {
            let isLast = restingChunks.isEmpty && idx == workingChunks.count - 1
            floors.append(HouseFloor(id: "working-\(idx)", kind: .working, slots: chunkSlots, isGround: isLast))
        }
        for (idx, chunkSlots) in restingChunks.enumerated() {
            let isLast = idx == restingChunks.count - 1
            floors.append(HouseFloor(id: "resting-\(idx)", kind: .resting, slots: chunkSlots, isGround: isLast))
        }

        if floors.isEmpty {
            floors.append(HouseFloor(id: "empty-ground", kind: .working, slots: [], isGround: true))
        } else if let last = floors.last, !last.isGround {
            floors[floors.count - 1] = HouseFloor(id: last.id, kind: last.kind, slots: last.slots, isGround: true)
        }

        return HouseScene(
            needing: needing,
            workingSlots: working,
            restingSlots: resting,
            floors: floors,
            workingPerFloor: cols.working,
            restingPerFloor: cols.resting,
            openGroup: openGroup
        )
    }

    private static func chunk<T>(_ items: [T], size: Int) -> [[T]] {
        let step = max(1, size)
        return stride(from: 0, to: items.count, by: step).map { Array(items[$0..<min($0 + step, items.count)]) }
    }

    private static let isoWithFractional: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()

    private static let isoBasic: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f
    }()

    private static func parsedDate(_ iso: String?) -> Date? {
        guard let iso, !iso.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return isoWithFractional.date(from: iso) ?? isoBasic.date(from: iso)
    }
}
