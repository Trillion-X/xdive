import AppKit
import ScreenLookMacChrome
import Combine
import CoreGraphics
import SwiftUI
import TrillionScreens
import XdiveClient
import XdiveCore

// MARK: - Surface Viewer Chrome & Responsive Action Layout Constants

/// Pure, unit-testable chrome geometry constants for the unified Surface Viewer window.
enum SurfaceViewerChrome {
    /// Single tight unified titlebar/toolbar height (34-38pt target; zero double titlebar).
    static let headerHeight: CGFloat = 44
    /// Leading clearance for macOS window traffic lights inside the unified 36pt bar.
    static let trafficLightLeadingClearance: CGFloat = 68
}

// MARK: - Direct-on-Surface Drawing State & Persisted Pinned Annotations (Normalized `0...1` Coordinates)

/// One freehand stroke drawn directly over a live screen surface in normalized `0...1` coordinates.
struct SurfaceDrawingStroke: Codable, Equatable, Sendable, Identifiable {
    struct Point: Codable, Equatable, Sendable {
        let x: Double
        let y: Double
        var cgPoint: CGPoint { CGPoint(x: x, y: y) }
        init(_ pt: CGPoint) { (x, y) = (Double(pt.x), Double(pt.y)) }
    }

    let id: UUID
    let colorHex: String
    let lineWidth: CGFloat
    var points: [CGPoint]
    var authorID: String?
    var authorName: String?
    var createdAt: Date?

    enum CodingKeys: String, CodingKey {
        case id, colorHex, lineWidth, points, authorID, authorName, createdAt
    }

    init(
        id: UUID = UUID(),
        colorHex: String,
        lineWidth: CGFloat = 3.0,
        points: [CGPoint] = [],
        authorID: String? = nil,
        authorName: String? = nil,
        createdAt: Date? = nil
    ) {
        self.id = id
        self.colorHex = colorHex
        self.lineWidth = lineWidth
        self.points = points
        self.authorID = authorID
        self.authorName = authorName
        self.createdAt = createdAt
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        colorHex = try c.decode(String.self, forKey: .colorHex)
        lineWidth = CGFloat(try c.decode(Double.self, forKey: .lineWidth))
        points = try c.decode([Point].self, forKey: .points).map(\.cgPoint)
        authorID = try c.decodeIfPresent(String.self, forKey: .authorID)
        authorName = try c.decodeIfPresent(String.self, forKey: .authorName)
        createdAt = try c.decodeIfPresent(Date.self, forKey: .createdAt)
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(colorHex, forKey: .colorHex)
        try c.encode(Double(lineWidth), forKey: .lineWidth)
        try c.encode(points.map(Point.init), forKey: .points)
        try c.encodeIfPresent(authorID, forKey: .authorID)
        try c.encodeIfPresent(authorName, forKey: .authorName)
        try c.encodeIfPresent(createdAt, forKey: .createdAt)
    }

    func serialized(authorID fallbackAuthorID: String? = nil, authorName fallbackAuthorName: String? = nil) -> [String: Any] {
        var out: [String: Any] = [
            "id": id.uuidString,
            "color": colorHex,
            "width": Double(lineWidth),
            "normalized": true,
            "points": points.map { [Double(($0.x * 10000).rounded() / 10000), Double(($0.y * 10000).rounded() / 10000)] },
        ]
        if let aid = authorID ?? fallbackAuthorID { out["author_id"] = aid }
        if let aname = authorName ?? fallbackAuthorName { out["author_name"] = aname }
        if let createdAt { out["created_at"] = ISO8601DateFormatter().string(from: createdAt) }
        return out
    }
}

/// One sent drawing pinned on a screen surface (shared between Wall thumbnails, Computer View, and Actor View).
struct PinnedSurfaceDrawing: Codable, Equatable, Sendable, Identifiable {
    let id: UUID
    let surfaceKey: String
    let authorID: String
    let authorName: String
    let colorHex: String
    let createdAt: Date
    let expiresAt: Date
    let strokes: [SurfaceDrawingStroke]
    let note: String?

    init(
        id: UUID = UUID(),
        surfaceKey: String,
        authorID: String,
        authorName: String,
        colorHex: String? = nil,
        createdAt: Date = Date(),
        expiresAt: Date? = nil,
        strokes: [SurfaceDrawingStroke],
        note: String? = nil
    ) {
        self.id = id
        self.surfaceKey = surfaceKey
        self.authorID = authorID
        self.authorName = authorName
        self.colorHex = colorHex ?? strokes.first?.colorHex ?? SurfaceDrawingState.swatches[0].hex
        self.createdAt = createdAt
        self.expiresAt = expiresAt ?? createdAt.addingTimeInterval(24 * 3600)
        self.strokes = strokes
        self.note = note
    }

    func isActive(at now: Date = Date()) -> Bool {
        expiresAt > now && !strokes.isEmpty
    }
}

/// Pure geometry helpers for clamping whisper-quiet author attribution pills inside any screen canvas.
enum SurfaceDrawingLayout {
    /// Bounding box of all points in normalized `0...1` coordinates.
    static func normalizedBounds(of strokes: [SurfaceDrawingStroke]) -> CGRect? {
        var minX = CGFloat.infinity, minY = CGFloat.infinity
        var maxX = -CGFloat.infinity, maxY = -CGFloat.infinity
        var any = false
        for stroke in strokes {
            for pt in stroke.points {
                any = true
                minX = min(minX, pt.x)
                minY = min(minY, pt.y)
                maxX = max(maxX, pt.x)
                maxY = max(maxY, pt.y)
            }
        }
        guard any else { return nil }
        return CGRect(x: minX, y: minY, width: max(0, maxX - minX), height: max(0, maxY - minY))
    }

    /// Top-left origin for the author pill, anchored neatly near the drawing's top-left corner and strictly
    /// clamped inside `[inset, max(inset, canvas.width - pill.width - inset)]` so edge strokes never clip off-frame.
    static func authorTagOrigin(
        for strokes: [SurfaceDrawingStroke],
        in canvasSize: CGSize,
        pillSize: CGSize,
        inset: CGFloat = 8
    ) -> CGPoint {
        let maxX = max(inset, canvasSize.width - pillSize.width - inset)
        let maxY = max(inset, canvasSize.height - pillSize.height - inset)
        guard let box = normalizedBounds(of: strokes) else {
            return CGPoint(x: inset, y: inset)
        }
        let rawX = box.minX * canvasSize.width
        let aboveY = box.minY * canvasSize.height - pillSize.height - 6
        let preferredY = aboveY >= inset ? aboveY : (box.maxY * canvasSize.height + 6)
        let clampedX = min(maxX, max(inset, rawX))
        let clampedY = min(maxY, max(inset, preferredY))
        return CGPoint(x: clampedX, y: clampedY)
    }
}

/// Pure, unit-testable state machine for direct-on-surface drawing shared across `ActorSurfaceTileView` & `ComputerCard`.
struct SurfaceDrawingState: Equatable, Sendable {
    struct Swatch: Equatable, Sendable, Identifiable {
        let id: String
        let label: String
        let hex: String
        let srgb: UInt32
        var needsDarkRing: Bool = false
    }

    /// Brand-locked 4 readable ink swatches across both light and dark screens:
    /// ethös Gold (`#FFC629`), Vermilion (`#E04A3A`), Cobalt Ink (`#2D6BE4`), Crisp White (`#FFFFFF`).
    static let swatches: [Swatch] = [
        Swatch(id: "gold", label: "Gold ink", hex: "#FFC629", srgb: 0xFFC629),
        Swatch(id: "red", label: "Red ink", hex: "#E04A3A", srgb: 0xE04A3A),
        Swatch(id: "blue", label: "Blue ink", hex: "#2D6BE4", srgb: 0x2D6BE4),
        Swatch(id: "white", label: "White ink", hex: "#FFFFFF", srgb: 0xFFFFFF, needsDarkRing: true),
    ]

    var selectedColorHex: String = swatches[0].hex
    var lineWidth: CGFloat = 3.2
    var strokes: [SurfaceDrawingStroke] = []
    var activeStroke: SurfaceDrawingStroke? = nil

    var hasStrokes: Bool {
        !strokes.isEmpty || (activeStroke?.points.isEmpty == false)
    }

    var strokeCount: Int {
        strokes.count + (activeStroke != nil ? 1 : 0)
    }

    var allStrokes: [SurfaceDrawingStroke] {
        var all = strokes
        if let active = activeStroke, !active.points.isEmpty {
            all.append(active)
        }
        return all
    }

    static func clampNormalized(_ pt: CGPoint) -> CGPoint {
        CGPoint(
            x: min(1, max(0, pt.x.isFinite ? pt.x : 0)),
            y: min(1, max(0, pt.y.isFinite ? pt.y : 0))
        )
    }

    mutating func beginStroke(at normalizedPoint: CGPoint) {
        let clamped = Self.clampNormalized(normalizedPoint)
        activeStroke = SurfaceDrawingStroke(
            colorHex: selectedColorHex,
            lineWidth: lineWidth,
            points: [clamped]
        )
    }

    mutating func appendPoint(_ normalizedPoint: CGPoint) {
        let clamped = Self.clampNormalized(normalizedPoint)
        if activeStroke == nil {
            beginStroke(at: clamped)
            return
        }
        if let last = activeStroke?.points.last {
            let dx = clamped.x - last.x
            let dy = clamped.y - last.y
            if hypot(dx, dy) < 0.0025 { return }
        }
        activeStroke?.points.append(clamped)
    }

    mutating func finishStroke() {
        guard let current = activeStroke else { return }
        activeStroke = nil
        guard !current.points.isEmpty else { return }
        strokes.append(current)
    }

    mutating func undo() {
        if activeStroke != nil {
            activeStroke = nil
            return
        }
        if !strokes.isEmpty {
            strokes.removeLast()
        }
    }

    mutating func clear() {
        activeStroke = nil
        strokes.removeAll()
    }

    func serializedPayload(authorID: String? = nil, authorName: String? = nil) -> [[String: Any]] {
        allStrokes.map { $0.serialized(authorID: authorID, authorName: authorName) }
    }

    static func color(forHex hex: String) -> Color {
        if let swatch = swatches.first(where: { $0.hex.caseInsensitiveCompare(hex) == .orderedSame }) {
            let h = swatch.srgb
            return Color(
                .sRGB,
                red: Double((h >> 16) & 0xFF) / 255.0,
                green: Double((h >> 8) & 0xFF) / 255.0,
                blue: Double(h & 0xFF) / 255.0
            )
        }
        let cleaned = hex.trimmingCharacters(in: CharacterSet(charactersIn: "#"))
        if cleaned.count == 6, let parsed = UInt32(cleaned, radix: 16) {
            return Color(
                .sRGB,
                red: Double((parsed >> 16) & 0xFF) / 255.0,
                green: Double((parsed >> 8) & 0xFF) / 255.0,
                blue: Double(parsed & 0xFF) / 255.0
            )
        }
        return Color(.sRGB, red: 1.0, green: 0.776, blue: 0.161)
    }
}

/// How big and how often pictures are taken. On the wall they are small and calm; the one that's open is sharp.
enum PictureCare {
    static let wall = (edge: 960, fps: 10)
    static let open = (edge: 2560, fps: 60)
}

// MARK: - The window's state

@MainActor
final class SurfaceViewerController: ObservableObject {
    /// The one picture that is open. Nil shows the wall.
    @Published private(set) var openTileID: String?
    /// The side the person looks from, the same next time as now.
    @Published var order: WallOrder {
        didSet {
            guard order != oldValue else { return }
            appState?.defaults.set(order.rawValue, forKey: Self.orderKey)
            most = Self.page
            if isVisible { syncActiveStreams() }
        }
    }
    /// Only these AIs, when the window was opened for a few of them.
    @Published var chosenActorIDs: Set<String> = []
    @Published var query = ""
    @Published var makingNew = false
    @Published private(set) var desktops: [AIDesktop] = []
    @Published var frames: [String: ActorSurfaceFrame] = [:]
    @Published var feedStates: [String: ActorSurfaceFeedState] = [:]
    @Published var attachments: [String: ActorSurfaceAttachment] = [:]
    @Published var availableWindows: [ActorSurfaceWindowCandidate] = []
    @Published private(set) var shared: [SharedScreen] = []
    @Published private(set) var friends: [RoomFriend] = []
    @Published private(set) var computers: [ComputerNow]
    /// Said in the window while it is left out of what others get to see. Nil: it can be photographed like any other.
    @Published var keptOut: KeptOut?
    /// Where the window the person is carrying would land.
    @Published var landing: HandOverTarget?
    /// What happened to an app that was let go there.
    @Published var handOverWords: [HandOverTarget: String] = [:]
    /// The person has the hands in the open picture.
    @Published private(set) var steppedIn = false
    private var steppedInto: String?
    @Published var lastInputStatus: String? = nil
    @Published var isVisible: Bool = false
    /// How many stand on the wall. With thousands, more come when the last of them is in sight.
    @Published private(set) var most = SurfaceViewerController.page
    private static let page = 120

    /// Pinned sent drawings per canonical surface key (`DesktopWall.annotationKey`), persisted across Wall navigation and reopen.
    @Published private(set) var pinnedDrawings: [String: [PinnedSurfaceDrawing]] = [:]
    private static let pinnedDrawingsKey = "xdive.wall.pinnedDrawings.v1"

    /// You stepped back into the room: it is for people, and there everybody has at least a face.
    var isRoom = false

    let surfaceHub: ActorSurfaceStreamHub
    let inputRouter: SurfaceInputRouter
    /// This Mac's own screens, live, while their place is in sight.
    let ownScreens: OwnScreens
    private let mine: () -> [OwnScreen]
    private var ownEdge = 0
    /// Where the person put everybody, on each side. Until they move somebody it is empty, and the wall keeps itself in order.
    private let boards: [WallOrder: SpatialCanvasState]

    private var topologyTask: Task<Void, Never>?
    private var inputLine: Task<Void, Never>?
    /// Whoever is on the wall keeps their seat while it is open, also when somebody else speaks up.
    private var seats: [String: Int] = [:]
    /// Pictures scrolled out of sight. They keep their last picture and cost nothing.
    private var outOfSight: Set<String> = []
    /// Until the wall has said where anybody stands, only the first of them count as seen.
    private var knowsPlaces = false
    /// Which view shows a picture now. When a picture changes its place, the new view comes before the old one goes.
    private var shownBy: [String: UUID] = [:]
    private var syncsSoon = false
    private var pictures: [String: LivePicture] = [:]
    /// What is captured now.
    private var captured: [String]?
    /// False while the whole window is covered, minimised or on another Space.
    private var windowIsSeen = true
    /// The shelf an app is carried to is out, and shows every desktop.
    private var shelfIsOpen = false
    /// Where each picture is, from the top-left corner of the wall.
    private(set) var wallPlaces: [String: CGRect] = [:]
    /// Where the window is on the screen, in Quartz points. Nil while it can't be seen.
    var windowFrame: () -> CGRect? = { nil }
    private var cancellables: Set<AnyCancellable> = []
    private weak var appState: AppState?

    private static let orderKey = "wallOrder", here = "this Mac"
    /// So many computers are asked who works there, also while they are out of sight. The others are asked once they are seen.
    private static let known = 12

    /// The same cursors and marks that stand on the screens.
    var cursors: LiveCursors? { appState?.overlay.cursors }
    var marks: LiveMarks? { appState?.overlay.marks }
    var canOpenDesktops: Bool { surfaceHub.desktops.canOpen }
    var screenRecordingGranted: Bool { surfaceHub.screenRecordingGranted }
    /// A few AIs are always looked at from their side.
    var side: WallOrder { isRoom || !chosenActorIDs.isEmpty ? .everyone : order }
    var board: SpatialCanvasState { boards[side] ?? SpatialCanvasState() }
    /// What is searched for stands in order, and so does a wall for a few.
    var isArranged: Bool { canArrange && !board.placements.isEmpty }

    init(
        appState: AppState,
        surfaceHub: ActorSurfaceStreamHub? = nil,
        inputRouter: SurfaceInputRouter? = nil,
        ownScreens: OwnScreens? = nil,
        mine: @escaping () -> [OwnScreen] = { [] }
    ) {
        let hub = surfaceHub ?? appState.actorSurfaceHub, store = appState.defaults
        self.appState = appState
        self.surfaceHub = hub
        self.computers = hub.computers.all
        self.inputRouter = inputRouter ?? SurfaceInputRouter(poster: CGEventPoster(), remoteTransport: hub.computers)
        self.ownScreens = ownScreens ?? OwnScreens()
        self.mine = mine
        self.boards = Dictionary(uniqueKeysWithValues: WallOrder.allCases.map { ($0, SpatialCanvasState(store: store, key: "wallPlaces.\($0.rawValue)")) })
        self.order = store.string(forKey: Self.orderKey).flatMap(WallOrder.init) ?? .everyone
        self.pinnedDrawings = Self.loadPinnedDrawings(from: store)
        bindHub(hub)
        bindActors(appState)
        hub.computers.ais = { [weak appState] in appState?.displayedActors.compactMap { $0.activity?.pid } ?? [] }
    }

    private func bindHub(_ hub: ActorSurfaceStreamHub) {
        hub.$frames
            .receive(on: RunLoop.main)
            .sink { [weak self] frames in
                self?.show(frames)
            }
            .store(in: &cancellables)

        hub.$feedStates
            .receive(on: RunLoop.main)
            .sink { [weak self] states in
                guard let self, states.count != feedStates.count || states.contains(where: { id, new in self.feedStates[id].map(new.looksLike) != true }) else { return }
                feedStates = states
            }
            .store(in: &cancellables)

        hub.desktops.$all
            .receive(on: RunLoop.main)
            .sink { [weak self] all in
                guard let self else { return }
                withAnimation(Theme.Motion.snappy) { self.desktops = all }
                self.somebodyCameOrWent()
            }
            .store(in: &cancellables)

        hub.$shared
            .receive(on: RunLoop.main)
            .sink { [weak self] screens in
                guard let self else { return }
                withAnimation(Theme.Motion.snappy) { self.shared = screens }
                self.somebodyCameOrWent()
            }
            .store(in: &cancellables)

        hub.$friends
            .receive(on: RunLoop.main)
            .sink { [weak self] now in withAnimation(Theme.Motion.snappy) { self?.friends = now } }
            .store(in: &cancellables)

        hub.computers.$all
            .receive(on: RunLoop.main)
            .sink { [weak self] all in
                guard let self else { return }
                let isSame = self.computers.map(\.id) == all.map(\.id)
                if isSame { self.computers = all } else { withAnimation(Theme.Motion.snappy) { self.computers = all } }
                if !isSame { self.somebodyCameOrWent() }
            }
            .store(in: &cancellables)

        hub.$attachments
            .receive(on: RunLoop.main)
            .sink { [weak self] atts in
                self?.attachments = atts
            }
            .store(in: &cancellables)

        hub.$availableWindows
            .receive(on: RunLoop.main)
            .sink { [weak self] wins in
                self?.availableWindows = wins
            }
            .store(in: &cancellables)
    }

    /// Each picture is told of the next one by itself. The wall is only drawn again when somebody gets one, loses it, or it has another size.
    private func show(_ now: [String: ActorSurfaceFrame]) {
        var isSame = now.count == frames.count
        for (id, frame) in now {
            if let live = pictures[id] {
                if live.image !== frame.image { live.image = frame.image }
            } else {
                pictures[id] = LivePicture(frame.image)
            }
            isSame = isSame && frames[id].map { ($0.width, $0.height, $0.windowID, $0.displayID) == (frame.width, frame.height, frame.windowID, frame.displayID) } == true
        }
        guard !isSame else { return }
        pictures = pictures.filter { now[$0.key] != nil }
        frames = now
    }

    private func bindActors(_ state: AppState) {
        // This Mac's pictures begin anew then. That also makes macOS say again who films.
        let workspace = NSWorkspace.shared.notificationCenter
        workspace.publisher(for: NSWorkspace.didWakeNotification).merge(with: workspace.publisher(for: NSWorkspace.sessionDidBecomeActiveNotification))
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                guard let self else { return }
                ownScreens.areOld()
                if isVisible { syncActiveStreams() }
            }
            .store(in: &cancellables)

        state.$displayedActors
            .dropFirst()
            .receive(on: RunLoop.main)
            .sink { [weak self] actors in
                self?.objectWillChange.send()
                self?.surfaceHub.desktops.follow(actors)
                self?.somebodyCameOrWent(again: false)
            }
            .store(in: &cancellables)
    }

    /// Whoever is open and leaves gives way to the wall.
    private func somebodyCameOrWent(again: Bool = true) {
        guard isVisible else { return }
        if openTileID != nil, openSpot() == nil { showWall() } else { syncActiveStreams(again: again) }
    }

    func activeStrip() -> ActiveActors.Strip {
        guard let state = appState else { return ActiveActors.Strip(visible: [], overflowCount: 0) }
        return ActiveActors.strip(from: state.displayedActors)
    }

    // MARK: Who is on the wall, and where they are

    private func owner(of desktop: AIDesktop) -> ActorSeen? {
        guard let id = desktop.ownerID, let actors = appState?.displayedActors else { return nil }
        return actors.first { $0.id == id || $0.id == desktop.shownAs } ?? actors.first { $0.name == id || ActiveActors.shortName(for: $0.name) == id }
    }

    private var owners: Set<String> { Set(desktops.compactMap { owner(of: $0)?.id }) }

    func status(of actor: ActorSeen) -> ActorAvatarStatus { ActiveActors.status(for: actor, needsAttention: false) }

    /// The AIs that are at work, speak or need the person. One that rests is found by its name, and has a face in the room.
    private func actors() -> [ActorSeen] {
        let strip = activeStrip(), everybody = strip.visible + strip.idleZombies
        guard chosenActorIDs.isEmpty else { return seated(everybody.filter { chosenActorIDs.contains($0.id) }) }
        return seated((query.isEmpty ? strip.visible : everybody).filter { actor in
            let status = status(of: actor)
            return isRoom || status != .idle || !query.isEmpty && DesktopWall.matches(query, [actor.name, actor.working_on ?? "", DesktopWall.asked(status)])
        })
    }

    /// Who needs the person sits in front when the wall opens. After that nobody changes seats, and whoever comes sits down at the end.
    private func seated(_ actors: [ActorSeen]) -> [ActorSeen] {
        let new = actors.filter { seats[SurfaceTile.id(of: $0)] == nil }
        for actor in new.filter({ status(of: $0) == .needsYou }) + new.filter({ status(of: $0) != .needsYou }) { seats[SurfaceTile.id(of: actor)] = seats.count }
        return actors.sorted { seats[SurfaceTile.id(of: $0), default: 0] < seats[SurfaceTile.id(of: $1), default: 0] }
    }

    /// The computers this AI works on besides this one, in the wall's order.
    private func places(of actor: ActorSeen) -> [ComputerNow] {
        let names = isRoom ? [] : surfaceHub.computers.places(of: actor)
        return names.isEmpty ? [] : computers.filter { names.contains($0.id) && !$0.entry.isThisMac }
    }

    /// An AI at the computer it works on, or else at its own window here. The window a person chose for it comes before both.
    private func tile(of actor: ActorSeen, at places: [ComputerNow]) -> SurfaceTile {
        let computer = attachments[actor.id] == nil ? places.first(where: \.entry.hasScreen) : nil
        guard computer == nil else { return .fromLocal(actor: actor, feedState: nil, frame: nil, attachment: nil, on: computer) }
        var tile = SurfaceTile.fromLocal(actor: actor, feedState: feedStates[actor.id], frame: frames[actor.id], attachment: attachments[actor.id])
        tile.live = pictures[actor.id]
        return tile
    }

    private func spot(of actor: ActorSeen) -> WallSpot {
        let places = places(of: actor), tile = tile(of: actor, at: places)
        let truth = surfaceHub.screenTruth(for: actor, isRoom: isRoom)
        return WallSpot(tile: tile, on: truth.computerNames)
    }

    private func tile(of desktop: AIDesktop, _ owner: ActorSeen?) -> SurfaceTile {
        var tile = SurfaceTile.fromDesktop(desktop, owner: owner, feedState: feedStates[desktop.id], frame: frames[desktop.id])
        tile.live = pictures[desktop.id]
        return tile
    }

    private func spot(of desktop: AIDesktop) -> WallSpot {
        let owner = owner(of: desktop)
        return WallSpot(tile: tile(of: desktop, owner), people: owner.map { [$0] } ?? [], on: isRoom ? [] : [Self.here])
    }

    /// A screen stands there once, with everybody who works on it.
    private func spot(at computer: ComputerNow, _ people: [ActorSeen]) -> WallSpot {
        // Whoever is alone there may be on computers without a screen as well, and nothing else would say so.
        let more = people.count == 1 ? people.flatMap(places(of:)).filter { !$0.entry.hasScreen } : []
        return WallSpot(tile: .fromComputer(computer), people: people, on: ([computer] + more).map(\.entry.name))
    }

    private func spot(of screen: SharedScreen) -> WallSpot { WallSpot(tile: .fromShared(screen), on: [screen.computer].compactMap { $0 }) }

    /// Who works on which computer. Whoever is on no other one, and has no desktop of their own, is on this Mac.
    private func whoIsWhere() -> (here: [ActorSeen], there: [String: [ActorSeen]]) {
        let owners = owners
        var here: [ActorSeen] = [], there: [String: [ActorSeen]] = [:]
        for actor in actors() {
            let places = places(of: actor)
            for computer in places { there[computer.id, default: []].append(actor) }
            if places.isEmpty, !owners.contains(actor.id) { here.append(actor) }
        }
        return (here, there)
    }

    /// Everybody, each with where they are and that screen when there is one: the person, the AIs, and the friends.
    private func everybody() -> [WallSpot] {
        let owners = owners
        let own = desktops.filter { desktop in chosenActorIDs.isEmpty || owner(of: desktop).map { chosenActorIDs.contains($0.id) } == true }.map { spot(of: $0) }
        let (_, there) = whoIsWhere()
        var others: [WallSpot] = [], shown: Set<String> = []
        for actor in actors() {
            let screens = attachments[actor.id] == nil ? places(of: actor).filter(\.entry.hasScreen) : []
            for computer in screens where shown.insert(computer.id).inserted { others.append(spot(at: computer, (there[computer.id] ?? []).filter { attachments[$0.id] == nil })) }
            if screens.isEmpty, !owners.contains(actor.id) { others.append(spot(of: actor)) }
        }
        guard chosenActorIDs.isEmpty else { return own + others }
        let you = isRoom ? [] : computers.filter(\.entry.isThisMac).map { WallSpot(tile: .fromComputer($0)) }
        let onlyHere = isRoom ? [] : friends.filter { friend in !shared.contains { $0.id.hasPrefix(friend.id + "/") } }.map { WallSpot(tile: .fromFriend($0)) }
        return you + own + others + shared.map { spot(of: $0) } + onlyHere
    }

    /// Every computer with everybody who works on it. The AIs' own desktops stand beside this Mac, since that is where they are.
    private func everyComputer() -> [WallSpot] {
        let (here, there) = whoIsWhere()
        // With more of them than anybody can look at, those where somebody works come first.
        let peopled = { (computer: ComputerNow) in computer.entry.isThisMac || there[computer.id] != nil }
        let all = computers.count <= Self.page ? computers : computers.filter(peopled) + computers.filter { !peopled($0) }
        var spots: [WallSpot] = []
        for computer in query.isEmpty ? Array(all.prefix(most)) : all {
            spots.append(WallSpot(tile: .fromComputer(computer), people: computer.entry.isThisMac ? here : there[computer.id] ?? []))
            if computer.entry.isThisMac { spots += desktops.map { spot(of: $0) } }
        }
        for tile in shared.map(SurfaceTile.fromShared) { spots.append(WallSpot(tile: tile, people: [tile.actor])) }
        return spots
    }

    func wall() -> Wall {
        var ids: Set<String> = []
        let found = (side == .everyone ? everybody() : everyComputer()).filter { spot in
            ids.insert(spot.id).inserted && (query.isEmpty || DesktopWall.matches(query, DesktopWall.words(for: spot, from: side, status: status(of:))))
        }
        var wall = Wall(found, most: most)
        if side == .computers, query.isEmpty, computers.count > most { wall.isMore = true }
        return wall
    }

    /// Everybody there is something to see of.
    func wallTiles() -> [SurfaceTile] { wall().screens.map(\.tile) }

    /// AIs with nothing to show: no desktop, no window xDive can find, and no screen where they work.
    func quietActors() -> [ActorSeen] { wall().rest.filter { !$0.tile.isComputer }.map(\.tile.actor) }

    /// What is open, with who works there. An AI without a picture opens too, to talk to it or give it a desktop.
    func openSpot() -> WallSpot? {
        guard let openTileID else { return nil }
        if let computer = computers.first(where: { "tile:computer:\($0.id)" == openTileID }) {
            let (here, there) = whoIsWhere()
            return WallSpot(tile: .fromComputer(computer), people: computer.entry.isThisMac ? here : there[computer.id] ?? [])
        }
        if let desktop = desktops.first(where: { "tile:\($0.id)" == openTileID }) { return spot(of: desktop) }
        if let screen = shared.first(where: { "tile:shared:\($0.id)" == openTileID }) { return spot(of: screen) }
        let strip = activeStrip()
        return (strip.visible + strip.idleZombies).first { SurfaceTile.id(of: $0) == openTileID }.map { spot(of: $0) }
    }

    func openTile() -> SurfaceTile? { openSpot()?.tile }

    // MARK: Moving around

    func open(actors: [ActorSeen]) {
        if !isVisible { (seats, most) = ([:], Self.page) }
        isVisible = true
        let these = Set(actors.map(\.id))
        chosenActorIDs = actors.count > 1 && these != Set(activeStrip().visible.map(\.id)) ? these : []
        if actors.count == 1, let only = actors.first { focusActor(only) } else { showWall() }
        startTopologyWatchdog()
    }

    /// Opens this AI's desktop, or where it works when it has none.
    func focusActor(_ actor: ActorSeen) {
        let own = desktops.first { owner(of: $0)?.id == actor.id }
        open(own.map { "tile:\($0.id)" } ?? SurfaceTile.id(of: actor))
    }

    /// A press on it. Whoever is alone at a computer is opened themselves, to talk to them, when that shows this same computer.
    func open(_ spot: WallSpot) {
        guard !spot.tile.isFriendWithoutScreen else { return }
        if side == .everyone, let computer = spot.tile.computer, spot.people.count == 1, !owners.contains(spot.people[0].id),
           tile(of: spot.people[0], at: places(of: spot.people[0])).computer?.id == computer.id { focusActor(spot.people[0]) } else { focusTile(spot.tile) }
    }

    func focusTile(_ tile: SurfaceTile) { open(tile.id) }
    func focusDesktop(_ id: String) { open("tile:\(id)") }
    func showWall() { open(nil) }

    func open(_ tileID: String?) {
        handBack()
        withAnimation(Theme.Motion.snappy) { openTileID = tileID }
        syncActiveStreams()
    }

    /// While only some of them stand here, moving one would forget where the others were.
    var canArrange: Bool { !isRoom && query.isEmpty && chosenActorIDs.isEmpty }

    /// Somebody was let go at another place. From now on everybody stays where they are.
    func arrange(_ id: String, by way: CGSize, in room: CGSize) {
        guard canArrange else { return }
        let places = wall().all.enumerated().compactMap { n, spot -> SpatialTilePlacement? in
            guard var frame = wallPlaces[spot.id] else { return nil }
            if spot.id == id { frame = frame.offsetBy(dx: way.width, dy: way.height) }
            return SpatialTilePlacement(id: spot.id, x: frame.minX - room.width / 2, y: frame.minY - room.height / 2, width: frame.width, height: frame.height, zIndex: spot.id == id ? wallPlaces.count + 1 : n + 1)
        }
        guard !places.isEmpty else { return }
        objectWillChange.send()
        board.take(places)
    }

    /// The wall keeps itself in order again.
    func cleanUp() {
        withAnimation(Theme.Motion.snappy) {
            objectWillChange.send()
            board.clear()
        }
    }

    func showMore() { most += Self.page }

    /// The person takes the hands. The AI waits, and is told why when it tries something.
    func stepIn() {
        steppedIn = true
        if let id = openTile()?.desktop?.id {
            steppedInto = id
            surfaceHub.desktops.stepIn(id)
        }
    }

    func handBack() {
        steppedIn = false
        lastInputStatus = nil
        guard let id = steppedInto else { return }
        steppedInto = nil
        let before = inputLine
        inputLine = Task { [inputRouter] in
            await before?.value
            inputRouter.giveKeysBack()
        }
        // Only an AI that was held up is told: the others never noticed.
        guard surfaceHub.desktops.handBack(id), let owner = surfaceHub.desktops[id].flatMap(owner(of:)) else { return }
        Task { _ = await appState?.steerActor(owner, text: "I'm done on your desktop. It's yours again: look first, things may have moved.") }
    }

    // MARK: Desktops

    /// It stands on the wall at once, as starting.
    @discardableResult
    func newDesktop(name: String, owner: ActorSeen?) -> String {
        makingNew = false
        return surfaceHub.desktops.open(name: name, ownerID: owner?.id, ownerName: owner?.name, session: owner?.sessionId, byPerson: true)
    }

    /// The first AI here that has no desktop yet.
    func nextOwner(_ actors: [ActorSeen]) -> ActorSeen? {
        let have = owners
        return actors.first { !have.contains($0.id) }
    }

    func closeDesktop(_ id: String) { surfaceHub.desktops.close(id) }

    // MARK: Handing an app over

    /// With no AI and no desktop there is nobody to hand anything to.
    var canTakeApps: Bool { canOpenDesktops && (!desktops.isEmpty || appState?.actors.isEmpty == false) }

    /// Everywhere an app can go: this computer's desktops, then the AIs that get one when it arrives.
    func takers() -> [SurfaceTile] {
        let owners = owners
        return desktops
            .filter { if case .failed = $0.state { return false } else { return true } }
            .map { tile(of: $0, owner(of: $0)) }
            + activeStrip().visible.filter { !owners.contains($0.id) }.map { tile(of: $0, at: []) }
    }

    func avatarKey(for actor: ActorSeen) -> String {
        let strip = activeStrip()
        return PopoverView.distinctAvatarKeys(for: strip.visible + strip.idleZombies)[actor.id] ?? actor.id
    }

    /// Who gets what is let go at this spot of the screen. A computer and a friend take nothing.
    func wallTarget(at point: CGPoint) -> HandOverTarget? {
        guard isVisible, windowIsSeen, let window = windowFrame(), window.contains(point) else { return nil }
        let takes = { (tile: SurfaceTile) in tile.shared == nil && !tile.isComputer && !tile.isFriendWithoutScreen }
        if let open = openTile() { return takes(open) ? HandOverTarget(open) : nil }
        let spot = CGPoint(x: point.x - window.minX, y: point.y - window.minY - SurfaceViewerChrome.headerHeight)
        guard spot.y > 0 else { return nil }
        // Where one lies over another, the one in front gets it.
        let there = wall().all.map(\.tile).filter { wallPlaces[$0.id]?.contains(spot) == true }
        let front = there.max { (board.placements[$0.id]?.zIndex ?? 0) < (board.placements[$1.id]?.zIndex ?? 0) }
        return front.flatMap { takes($0) ? HandOverTarget($0) : nil }
    }

    func setShelfOpen(_ open: Bool) {
        shelfIsOpen = open
        syncActiveStreams()
    }

    /// Moves the window there and tells the AI. An AI without a desktop gets one.
    func give(_ window: PlacedWindow?, home: CGRect, to target: HandOverTarget) async -> Bool {
        guard let window else { return false }
        let desktops = surfaceHub.desktops
        var made: String?
        let id: String
        switch target {
        case .desktop(let desktopID): id = desktopID
        case .actor(let actorID):
            let owner = appState?.actors.first { $0.id == actorID }
            id = newDesktop(name: owner.map { ActiveActors.shortName(for: $0.name) } ?? "Desktop", owner: owner)
            made = id
        }
        guard await desktops.move(window, to: id, home: home) else {
            made.map(desktops.close)
            return false
        }
        desktops.personGave(id)
        if let desktop = desktops[id], let owner = owner(of: desktop) {
            _ = await appState?.steerActor(owner, text: """
                I put my \(window.appName) window on your own desktop, "\(desktop.name)". Work in it there: \
                xdive_observe shows you that desktop now.
                """)
        }
        return true
    }

    /// The windows on a desktop, one row for each, front to back.
    func windows(on id: String) -> [PlacedWindow] { surfaceHub.desktops.windows(on: id) }

    /// Puts it back where the person had it, and in front: they asked for it.
    func takeBack(_ window: PlacedWindow, from id: String) async {
        let owner = surfaceHub.desktops[id].flatMap(owner(of:))
        guard await surfaceHub.desktops.takeBack(window, from: id, inFront: true) else {
            lastInputStatus = "\(window.appName) didn't move. Try again."
            return
        }
        lastInputStatus = nil
        if let owner { _ = await appState?.steerActor(owner, text: "I took my \(window.appName) window back from your desktop.") }
    }

    // MARK: Only what somebody looks at costs anything

    /// Told by the wall where a picture is now.
    func stands(_ tile: SurfaceTile, at frame: CGRect, in room: CGSize, by view: UUID) {
        (shownBy[tile.id], wallPlaces[tile.id]) = (view, frame)
        if !knowsPlaces {
            knowsPlaces = true
            syncsSoonAgain()
        }
        setSeen(frame.intersects(CGRect(origin: .zero, size: room)), tile.id)
    }

    func leaves(_ tile: SurfaceTile, by view: UUID) {
        guard shownBy[tile.id] == view else { return }
        (shownBy[tile.id], wallPlaces[tile.id]) = (nil, nil)
        setSeen(false, tile.id)
    }

    private func setSeen(_ seen: Bool, _ id: String) {
        if seen ? outOfSight.remove(id) != nil : outOfSight.insert(id).inserted { syncsSoonAgain() }
    }

    /// Many come and go in one turn, and are looked after together.
    private func syncsSoonAgain() {
        guard openTileID == nil, isVisible, !syncsSoon else { return }
        syncsSoon = true
        DispatchQueue.main.async { [weak self] in
            self?.syncsSoon = false
            self?.syncActiveStreams(again: false)
        }
    }

    func setWindowSeen(_ seen: Bool) {
        guard windowIsSeen != seen else { return }
        windowIsSeen = seen
        if isVisible { syncActiveStreams() }
    }

    /// One thing the person did on a picture they are in. They are sent one after the other, in the order they happened.
    func input(_ kind: SurfaceInputEventKind, at spot: CGPoint?, _ more: StepInNSView.More = .init(), on tile: SurfaceTile) {
        let before = inputLine
        inputLine = Task { [weak self] in
            await before?.value
            await self?.route(kind, at: spot, more, on: tile)
        }
    }

    /// Sends it to the app at that spot. The person's own pointer and the app they have in front stay as they are.
    @discardableResult
    func route(_ kind: SurfaceInputEventKind, at spot: CGPoint?, _ more: StepInNSView.More = .init(), on tile: SurfaceTile) async -> SurfaceRoutedInput? {
        let event = SurfaceInputEvent(
            kind: kind, u: spot?.x, v: spot?.y, dx: more.dx, dy: more.dy,
            button: more.button, clicks: more.clicks, key: more.key, text: more.text, modifiers: more.modifiers
        )
        do {
            let routed = try await inputRouter.send(event, to: tile)
            if kind != .mouseMove { lastInputStatus = nil }
            return routed
        } catch {
            if kind != .mouseMove {
                switch error as? SurfaceInputAccessError {
                case .nothingThere: lastInputStatus = "Not sent: there's no app at that spot"
                case .somebodyActsThere: lastInputStatus = "Not sent: an AI is using that app. Try again"
                case .remoteControlFailed(let reason): lastInputStatus = reason
                default: lastInputStatus = "Not sent: this screen can't take that"
                }
            }
            return nil
        }
    }

    func stop() {
        handBack()
        isVisible = false
        topologyTask?.cancel()
        topologyTask = nil
        syncActiveStreams()
    }

    @discardableResult
    func attachWindow(_ candidate: ActorSurfaceWindowCandidate, for actor: ActorSeen) -> ActorSurfaceAttachment {
        surfaceHub.attachWindow(candidate, for: actor)
    }

    func detachSurface(for actorID: String) {
        surfaceHub.detachSurface(for: actorID)
    }

    func refreshAvailableWindows() async {
        await surfaceHub.refreshAvailableWindows()
    }

    /// A picture is only fetched of what somebody looks at. The first of them are asked without one as well: both sides say who works where.
    private func lookAtComputers(_ inSight: Set<String>) {
        guard isVisible, windowIsSeen, !isRoom else { return surfaceHub.computers.look(.nobody) }
        let known = Set((computers.filter(\.entry.isThisMac) + computers.filter { !$0.entry.isThisMac }.prefix(Self.known)).map(\.id))
        if openTileID != nil { return surfaceHub.computers.look(.open(openTile()?.computer?.id, known: known)) }
        surfaceHub.computers.look(.wall(seen: Set(computers.map(\.id).filter { inSight.contains("tile:computer:\($0)") }), known: known))
    }

    /// The same screens stay the same ones, so a picture that grows doesn't blink.
    private func lookAtThisMac(_ inSight: Set<String>) {
        let id = computers.first(where: \.entry.isThisMac).map { "tile:computer:\($0.id)" }
        let isOpen = id != nil && openTileID == id
        let isSeen = isOpen || openTileID == nil && !shelfIsOpen && id.map(inSight.contains) == true
        guard isVisible, windowIsSeen, !isRoom, isSeen else {
            if !ownScreens.all.isEmpty { ownScreens.close() }
            return
        }
        let ofAIs = Set(desktops.compactMap(\.displayID)), now = mine().filter { !ofAIs.contains($0.id) }
        let care = isOpen ? PictureCare.open : PictureCare.wall
        let isSame = now.map(\.id) == ownScreens.all.map(\.id) && now.map(\.frame) == ownScreens.all.map(\.frame)
        guard !isSame || ownEdge != care.edge || ownScreens.hasEnded else { return }
        ownEdge = care.edge
        ownScreens.open(isSame ? ownScreens.all : now, near: care, far: care)
    }

    /// `again` looks for windows and desktops that came or went, also when the same ones are asked for as before.
    private func syncActiveStreams(again: Bool = true) {
        let inSight = isVisible && windowIsSeen && openTileID == nil ? Set(wall().all.prefix(knowsPlaces || isRoom ? .max : Self.known).map(\.id)).subtracting(outOfSight) : []
        lookAtComputers(inSight)
        lookAtThisMac(inSight)
        if shelfIsOpen { return capture([], desktops.map(\.id), PictureCare.wall, again) }
        guard isVisible, windowIsSeen else {
            captured = nil
            surfaceHub.stopAll()
            return
        }
        if openTileID != nil {
            let tile = openTile(), isWindow = tile.map { $0.desktop == nil && $0.shared == nil && $0.computer == nil } == true
            return capture(isWindow ? tile.map { [$0.actor] } ?? [] : [], tile?.desktop.map { [$0.id] } ?? [], PictureCare.open, again)
        }
        // When "This Mac" is already shown on the wall, only stream local windows for actors with an explicit
        // user attachment. Auto-matching host workspace windows onto unattached local actors duplicates the
        // person's Mac desktop or surfaces blank occluded windows in the top screen row.
        let owners = owners
        let showsThisMac = !isRoom && computers.contains(where: \.entry.isThisMac)
        let here = side == .everyone
            ? actors().filter { !owners.contains($0.id) && tile(of: $0, at: places(of: $0)).computer == nil && (!showsThisMac || attachments[$0.id] != nil) }
            : []
        capture(here.filter { inSight.contains(SurfaceTile.id(of: $0)) }, desktops.map(\.id).filter { inSight.contains("tile:\($0)") }, PictureCare.wall, again)
    }

    // MARK: Canonical Hover Glance Popover (shared with TeammatesView / OverlayController)

    /// Opens or dismisses the ONE canonical `ActorHoverGlanceCard` popover when hovering an actor on the wall.
    func hoverActor(_ actor: ActorSeen, avatarKey: String, inside: Bool, anchor: ActorHoverAnchorBox) {
        guard let state = appState else { return }
        let glance = state.overlay.actorHoverGlance
        guard inside else {
            glance.endHover(actorID: actor.id)
            return
        }
        glance.appearance = state.appearanceMode.nsAppearance
        glance.surfaceHub = surfaceHub
        let connected = Set(state.displayedActors.map { ActiveActors.shortName(for: $0.name).lowercased() })
        let actorStatus = status(of: actor)
        let truth = surfaceHub.screenTruth(for: actor, isRoom: isRoom)
        glance.beginHover(
            actor: actor,
            avatarKey: avatarKey,
            anchorRect: anchor.quartzScreenRect(),
            connectedNames: connected,
            needsAttention: actorStatus == .needsYou,
            speechLevel: actor.speaking ? 0.5 : 0,
            screenTruth: truth,
            isStillThere: { anchor.isUnderPointer }
        )
    }

    /// Keyboard / context-menu trigger for the same canonical `ActorHoverGlanceCard` (`without-a-mouse`).
    func presentHoverGlance(for actor: ActorSeen, avatarKey: String, anchor: ActorHoverAnchorBox) {
        guard let state = appState else { return }
        let glance = state.overlay.actorHoverGlance
        glance.appearance = state.appearanceMode.nsAppearance
        glance.surfaceHub = surfaceHub
        let connected = Set(state.displayedActors.map { ActiveActors.shortName(for: $0.name).lowercased() })
        let actorStatus = status(of: actor)
        let truth = surfaceHub.screenTruth(for: actor, isRoom: isRoom)
        glance.presentImmediately(
            actor: actor,
            avatarKey: avatarKey,
            anchorRect: anchor.quartzScreenRect(),
            connectedNames: connected,
            needsAttention: actorStatus == .needsYou,
            speechLevel: actor.speaking ? 0.5 : 0,
            screenTruth: truth
        )
    }

    func dismissHoverGlance() {
        appState?.overlay.actorHoverGlance.dismissImmediately()
    }

    // MARK: Persisted Surface Drawings (survive Wall <-> Screen navigation & reopen)

    var localAuthorName: String { appState?.localAuthorName ?? "You" }
    var localAuthorID: String { appState?.localAuthorID ?? "actor:local" }

    func drawings(for tile: SurfaceTile, at now: Date = Date()) -> [PinnedSurfaceDrawing] {
        let key = DesktopWall.annotationKey(for: tile)
        return (pinnedDrawings[key] ?? []).filter { $0.isActive(at: now) }
    }

    @discardableResult
    func pinDrawing(
        for tile: SurfaceTile,
        strokes: [SurfaceDrawingStroke],
        authorID: String? = nil,
        authorName: String? = nil,
        note: String? = nil,
        ttl: TimeInterval = 24 * 3600
    ) -> PinnedSurfaceDrawing? {
        let nonEmpty = strokes.filter { !$0.points.isEmpty }
        guard !nonEmpty.isEmpty else { return nil }
        let key = DesktopWall.annotationKey(for: tile)
        let resolvedID = authorID ?? localAuthorID
        let resolvedName = authorName ?? localAuthorName
        let now = Date()
        let attributed = nonEmpty.map { stroke in
            SurfaceDrawingStroke(
                id: stroke.id,
                colorHex: stroke.colorHex,
                lineWidth: stroke.lineWidth,
                points: stroke.points,
                authorID: stroke.authorID ?? resolvedID,
                authorName: stroke.authorName ?? resolvedName,
                createdAt: stroke.createdAt ?? now
            )
        }
        let pinned = PinnedSurfaceDrawing(
            surfaceKey: key,
            authorID: resolvedID,
            authorName: resolvedName,
            colorHex: attributed.first?.colorHex,
            createdAt: now,
            expiresAt: now.addingTimeInterval(ttl),
            strokes: attributed,
            note: note?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false ? note : nil
        )
        var list = (pinnedDrawings[key] ?? []).filter { $0.isActive(at: now) }
        list.append(pinned)
        pinnedDrawings[key] = list
        savePinnedDrawings()
        return pinned
    }

    func clearDrawing(id: UUID, for tile: SurfaceTile) {
        let key = DesktopWall.annotationKey(for: tile)
        guard var list = pinnedDrawings[key] else { return }
        list.removeAll { $0.id == id }
        pinnedDrawings[key] = list.isEmpty ? nil : list
        savePinnedDrawings()
    }

    func clearAllDrawings(for tile: SurfaceTile) {
        let key = DesktopWall.annotationKey(for: tile)
        guard pinnedDrawings[key] != nil else { return }
        pinnedDrawings.removeValue(forKey: key)
        savePinnedDrawings()
    }

    private func savePinnedDrawings() {
        guard let store = appState?.defaults else { return }
        let now = Date()
        let active = pinnedDrawings.mapValues { $0.filter { $0.isActive(at: now) } }.filter { !$0.value.isEmpty }
        if let data = try? JSONEncoder().encode(active) {
            store.set(data, forKey: Self.pinnedDrawingsKey)
        }
    }

    private static func loadPinnedDrawings(from store: UserDefaults) -> [String: [PinnedSurfaceDrawing]] {
        guard let data = store.data(forKey: Self.pinnedDrawingsKey),
              let decoded = try? JSONDecoder().decode([String: [PinnedSurfaceDrawing]].self, from: data) else {
            return [:]
        }
        let now = Date()
        return decoded.mapValues { $0.filter { $0.isActive(at: now) } }.filter { !$0.value.isEmpty }
    }

    private func capture(_ actors: [ActorSeen], _ desktops: [String], _ care: (edge: Int, fps: Int), _ again: Bool) {
        let now = actors.map(\.id) + desktops + ["\(care.edge)"]
        guard again || now != captured else { return }
        captured = now
        surfaceHub.setActiveTargets(actors, among: appState?.displayedActors ?? [], desktops: desktops, maxEdgePx: care.edge, targetFPS: care.fps)
    }

    /// Lightweight topology refresh while the viewer is open so newly opened background windows
    /// or attached displays appear automatically — zero screenshot polling (real `SCStream` pushes frames).
    private func startTopologyWatchdog() {
        topologyTask?.cancel()
        guard isVisible else { return }
        topologyTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(3))
                guard let self, !Task.isCancelled, self.isVisible else { break }
                self.syncActiveStreams()
            }
        }
    }
}

// MARK: - The window (it never takes the focus from the app in front)

/// Stands beside whatever the person has in front and never takes the keys from it. A text field in it still gets what they type.
final class SurfaceViewerPanel: NSPanel {
    /// Somebody pressed or typed something in it.
    var onUse: (() -> Void)?

    init(contentViewController: NSViewController) {
        super.init(
            contentRect: NSRect(x: 0, y: 0, width: 640, height: 430),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        self.contentViewController = contentViewController
        title = ""
        titleVisibility = .hidden
        titlebarAppearsTransparent = true
        level = .floating
        isFloatingPanel = true
        hidesOnDeactivate = false
        becomesKeyOnlyIfNeeded = true
        isReleasedWhenClosed = false
        initialFirstResponder = nil
        collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        sharingType = .readOnly
        setAccessibilityLabel("Screens")
    }

    override func sendEvent(_ event: NSEvent) {
        if [.leftMouseDown, .rightMouseDown, .otherMouseDown, .keyDown].contains(event.type) { onUse?() }
        super.sendEvent(event)
    }
}

@MainActor
final class SurfaceViewerWindowController: NSObject, NSWindowDelegate {
    private let state: AppState
    let controller: SurfaceViewerController
    private(set) var window: NSWindow?
    private let recording: RecordingWatch
    private let pointer: () -> CGPoint
    private var keepsOut: AnyCancellable?
    private var isOut = true
    private var saysSoon: Task<Void, Never>?

    /// It opened because the pointer rests on its sign, and nobody has done anything in it yet.
    private(set) var isPeek = false
    private var peeking: Task<Void, Never>?
    private weak var panels: ScreenLookHoverPopoverGroup?
    /// The wall's name among the panels of the menu.
    static let sign = "screens"
    private static let frameName = "xdive-desktops"

    init(state: AppState, surfaceHub: ActorSurfaceStreamHub? = nil, recording: RecordingWatch? = nil, saysAfter: Duration = .milliseconds(800),
         pointer: @escaping () -> CGPoint = { NSEvent.mouseLocation }) {
        self.state = state
        self.controller = SurfaceViewerController(appState: state, surfaceHub: surfaceHub, mine: StepBack.yourScreens)
        let recording = recording ?? RecordingWatch(films: WhoFilms())
        (self.recording, self.pointer) = (recording, pointer)
        super.init()
        // At once, so a recording gets as little of it as macOS allows.
        let share = state.surfaceShare
        // Whoever lets their AIs see xDive too still keeps the screens of their other computers to themselves.
        let seenByAIs = state.$letModelSeeXdive.combineLatest(state.$captureMode, state.$privateApp).map { seesXdive, mode, app in
            mode == .app ? Apps.find(app)?.processIdentifier == getpid() : seesXdive
        }
        let isShared = share.$isSharing.combineLatest(share.$isLinkOnly, share.$sharedInRoom).map { $0 && !$1 || $2 != nil }
        keepsOut = recording.$now.combineLatest(isShared, seenByAIs).sink { [weak self] uses, isShared, isSeenByAIs in
            guard let self else { return }
            isOut = isShared || isSeenByAIs || !uses.isEmpty
            markWindow()
            say(DesktopWall.keptOut(of: uses, isShared: isShared, isSeenByAIs: isSeenByAIs), after: saysAfter)
        }
        controller.windowFrame = { [weak self] in
            guard let window = self?.window, window.isVisible else { return nil }
            return CGRect(origin: Displays.toAppKit(CGPoint(x: window.frame.minX, y: window.frame.maxY)), size: window.frame.size)
        }
    }

    /// macOS has one mark for both: what a recording doesn't get isn't in the person's own screenshots either. So it is only set while something records.
    private func markWindow() { window?.sharingType = isOut ? NSWindow.SharingType.none : NSWindow.SharingType.readOnly }

    /// A screenshot looks like the beginning of a film, for up to 0.6 seconds as measured. The window is marked, but nothing is said about it.
    private func say(_ words: KeptOut?, after wait: Duration) {
        saysSoon?.cancel()
        guard let words, controller.keptOut == nil else { return controller.keptOut = words }
        saysSoon = Task { [weak self] in
            try? await Task.sleep(for: wait)
            if !Task.isCancelled { self?.controller.keptOut = words }
        }
    }

    func show(actors: [ActorSeen]) {
        stays()
        let window = readyWindow()
        window.level = .floating
        if !window.isVisible, !window.setFrameUsingName(Self.frameName) { window.center() }
        controller.open(actors: actors)
        window.orderFront(nil)
        // Never leave automatic initial first-responder focus on the header segmented control on open.
        window.makeFirstResponder(nil)
    }

    /// What the person chose in the settings: the room that shows these pictures looks the same.
    var appearance: NSAppearance? { state.appearanceMode.nsAppearance }

    private func readyWindow() -> NSWindow {
        // Before anybody can see it, it is known whether a recording runs.
        recording.start()
        if let window {
            window.appearance = appearance
            return window
        }
        let root = SurfaceViewerView(state: state, controller: controller)
        let host = NSHostingController(rootView: ScreenOpener.open("screen:xdive/surface-viewer") { root })
        // Collapse macOS's default top titlebar safe-area inset so the header sits flush with the traffic lights (zero double top bar).
        host.safeAreaRegions = []
        let panel = SurfaceViewerPanel(contentViewController: host)
        panel.appearance = appearance
        panel.minSize = NSSize(width: 480, height: 340)
        panel.setContentSize(NSSize(width: 1080, height: 680))
        panel.delegate = self
        panel.onUse = { [weak self] in self?.stays() }
        window = panel
        markWindow()
        return panel
    }

    func close() {
        endPeek()
        controller.dismissHoverGlance()
        // First it's gone from the screen, and only then does nobody watch who films it.
        window?.orderOut(nil)
        controller.stop()
        recording.stop()
    }

    // MARK: Opening from its sign

    /// It is one of the panels of the menu: it opens like the others when the pointer rests on its sign, and goes when the pointer has left both.
    /// Whoever does something in it keeps it.
    func joins(_ group: ScreenLookHoverPopoverGroup, at sign: @escaping () -> CGRect) {
        group.register(
            id: Self.sign,
            onPresent: { [weak self, weak group] in
                guard let self, let group, self.window?.isVisible != true, !sign().isEmpty else {
                    group?.dismiss(id: Self.sign, recordWarmTimestamp: false)
                    return
                }
                peek(from: sign, in: group)
            },
            onDismiss: { [weak self] in self?.goes() },
            isPointerProtected: { true },
            isPanelVisible: { [weak self] in self?.isPeek == true }
        )
    }

    private func peek(from sign: @escaping () -> CGRect, in group: ScreenLookHoverPopoverGroup) {
        let window = readyWindow(), there = sign()
        let screen = NSScreen.screens.first { $0.frame.contains(CGPoint(x: there.midX, y: there.midY)) } ?? NSScreen.main
        let room = screen?.visibleFrame ?? CGRect(x: 0, y: 0, width: 1440, height: 900)
        // It hangs from its sign and never covers it.
        let size = CGSize(width: window.frame.width, height: min(window.frame.height, max(window.minSize.height, there.minY - room.minY - 12)))
        (isPeek, panels) = (true, group)
        window.level = NSWindow.Level(rawValue: ScreenLookHoverPopoverPanel.defaultPopoverLevel.rawValue)
        window.setFrame(ScreenLookHoverPopoverPlacement.compute(bubbleSize: size, triggerRect: there, visibleFrame: room).frame, display: false)
        controller.open(actors: [])
        window.orderFrontRegardless()
        window.makeFirstResponder(nil)
        peeking = Task { [weak self, weak group] in
            var away = 0
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(100))
                guard let self, let group, !Task.isCancelled else { return }
                let near = [window.frame, sign()].contains { !$0.isEmpty && $0.insetBy(dx: -4, dy: -4).contains(self.pointer()) }
                away = near || NSEvent.pressedMouseButtons != 0 ? 0 : away + 100
                if away >= group.leaveGraceMs { return self.goes() }
            }
        }
    }

    /// Another panel opened, the menu closed, or the pointer left. The press that closes the menu may be one in here: then it stays.
    private func goes() {
        guard isPeek, let window, !(NSEvent.pressedMouseButtons != 0 && window.frame.contains(pointer())) else { return }
        close()
    }

    private func stays() {
        guard isPeek else { return }
        endPeek()
        window?.level = .floating
    }

    private func endPeek() {
        guard isPeek else { return }
        isPeek = false
        peeking?.cancel()
        peeking = nil
        panels?.dismiss(id: Self.sign)
    }

    // MARK: Stepping aside

    /// While you are in the room that shows these pictures: whether this window was here, what was open in it, and whom it was about.
    private var aside: (isShown: Bool, open: String?, chosen: Set<String>)?

    func stepAside() {
        // A look in passing is over, and doesn't come back.
        aside = (window?.isVisible == true && !isPeek, controller.openTileID, controller.chosenActorIDs)
        endPeek()
        controller.dismissHoverGlance()
        window?.orderOut(nil)
        recording.stop()
        controller.setWindowSeen(true)
    }

    func comeBack() {
        guard let was = aside else { return }
        aside = nil
        guard was.isShown else { return controller.stop() }
        let window = readyWindow()
        controller.chosenActorIDs = was.chosen
        controller.open(was.open)
        window.orderFront(nil)
    }

    func windowDidChangeOcclusionState(_ notification: Notification) {
        guard let window, aside == nil else { return }
        controller.setWindowSeen(window.occlusionState.contains(.visible))
    }

    /// Where the person put it is where it opens the next time. Where a look in passing hung is not.
    func windowDidMove(_ notification: Notification) { keepsPlace() }
    func windowDidEndLiveResize(_ notification: Notification) { keepsPlace() }
    private func keepsPlace() { if !isPeek, let window, window.isVisible { window.saveFrame(usingName: Self.frameName) } }

    nonisolated func windowWillClose(_ notification: Notification) {
        Task { @MainActor [weak self] in
            self?.close()
        }
    }
}

// MARK: - Its sign in the menu

/// The wall opens when the pointer rests here, like what its neighbours open, and a press keeps it.
struct WallSign: View {
    let state: AppState
    @ObservedObject var group: ScreenLookHoverPopoverGroup
    var title: String? = nil
    let open: () -> Void
    @ViewState private var place = OnScreen.Place()

    var body: some View {
        let id = SurfaceViewerWindowController.sign
        ScreenLookTactileButton(title: title, symbol: "square.grid.2x2", variant: .subtle, isOpen: group.activeID == id, accessibilityLabelText: "Screens", action: open)
            .background(OnScreen(place: place) { $0 ? group.beginHover(id: id) : group.endHover(id: id) })
            .onAppear { state.onWallSign?(group) { [place] in place.frame } }
            .onDisappear { group.unregister(id: id) }
    }
}

/// Where a part of a window is on the screen, and whether the pointer is over it, also while another app is in front.
private struct OnScreen: NSViewRepresentable {
    @MainActor final class Place {
        weak var view: NSView?
        /// Empty while nobody can see it.
        var frame: CGRect {
            guard let view, let window = view.window, window.isVisible else { return .zero }
            return window.convertToScreen(view.convert(view.bounds, to: nil))
        }
    }

    final class Watch: NSView {
        var over: (Bool) -> Void = { _ in }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        override func updateTrackingAreas() {
            super.updateTrackingAreas()
            trackingAreas.forEach(removeTrackingArea)
            addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self))
        }
        override func mouseEntered(with event: NSEvent) { over(true) }
        override func mouseExited(with event: NSEvent) { over(false) }
    }

    let place: Place
    let over: (Bool) -> Void
    func makeNSView(context: Context) -> Watch { Watch() }
    func updateNSView(_ view: Watch, context: Context) { (place.view, view.over) = (view, over) }
}

// MARK: - What the window shows

/// Environment action allowing any `SurfaceActionDock` (ComputerCard, ActorSurfaceTileView, future views)
/// to open the contextual `SurfaceCommandPalette` (`⌘K`) without coupling to `DesktopWall.swift`.
private struct OpenSurfacePaletteKey: EnvironmentKey {
    static let defaultValue: @MainActor () -> Void = {}
}

private extension EnvironmentValues {
    var openSurfacePalette: @MainActor () -> Void {
        get { self[OpenSurfacePaletteKey.self] }
        set { self[OpenSurfacePaletteKey.self] = newValue }
    }
}

struct SurfaceViewerView: View {
    let state: AppState
    @ObservedObject var controller: SurfaceViewerController
    var initialDrawing: Bool = false
    var initialControlling: Bool = false
    var initialDraftStrokes: [SurfaceDrawingStroke] = []
    /// Optional deterministic fixture overrides for visual proofs (`EveryScreenPictures`).
    var previewControlRequest: HostControlRequest? = nil
    var previewActiveController: ActiveGuestController? = nil
    var previewNow: Date = Date()
    /// Optional deterministic Wave 3 palette preview (`SurfaceCommandPalette`).
    var previewPaletteOpen: Bool = false
    var previewPaletteSubViewID: String? = nil

    @ViewState private var paletteNav = SurfacePaletteNavigationState()
    @StateObject private var paletteService: SurfacePaletteService

    init(
        state: AppState,
        controller: SurfaceViewerController,
        initialDrawing: Bool = false,
        initialControlling: Bool = false,
        initialDraftStrokes: [SurfaceDrawingStroke] = [],
        previewControlRequest: HostControlRequest? = nil,
        previewActiveController: ActiveGuestController? = nil,
        previewNow: Date = Date(),
        previewPaletteOpen: Bool = false,
        previewPaletteSubViewID: String? = nil
    ) {
        self.state = state
        self.controller = controller
        self.initialDrawing = initialDrawing
        self.initialControlling = initialControlling
        self.initialDraftStrokes = initialDraftStrokes
        self.previewControlRequest = previewControlRequest
        self.previewActiveController = previewActiveController
        self.previewNow = previewNow
        self.previewPaletteOpen = previewPaletteOpen
        self.previewPaletteSubViewID = previewPaletteSubViewID
        _paletteService = StateObject(wrappedValue: previewPaletteOpen ? SurfacePaletteService.previewFixture() : SurfacePaletteService(appState: state))
    }

    @Environment(\.popoverShotStatic) private var shotStatic

    private var strip: ActiveActors.Strip { controller.activeStrip() }

    private var avatarKeys: [String: String] {
        PopoverView.distinctAvatarKeys(for: strip.visible + strip.idleZombies + (controller.shared.map(SurfaceTile.fromShared) + controller.friends.map(SurfaceTile.fromFriend)).map(\.actor))
    }

    var body: some View {
        let open = controller.openSpot()
        VStack(spacing: 0) {
            header(isOpen: open != nil)
            if let open {
                opened(open)
                    .padding([.horizontal, .bottom], Theme.Space.s16)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScreenOpener.open("screen:xdive/spatial-canvas") { DesktopWallView(controller: controller, avatarKeys: avatarKeys) }
            }
        }
        .background { WallStudioSurface() }
        .environment(\.openSurfacePalette, { paletteNav.open() })
        .blur(radius: controller.makingNew ? 12 : 0)
        .overlay(alignment: .top) {
            if let active = previewActiveController {
                HostActiveControlBanner(controller: active, onStop: {})
                    .padding(.top, 8)
            } else if !shotStatic {
                HostControlActiveOverlay(share: state.surfaceShare)
                    .padding(.top, 8)
            }
        }
        .overlay(alignment: .top) {
            if let request = previewControlRequest {
                HostControlRequestCard(
                    request: request,
                    staticNow: previewNow,
                    onDecline: {},
                    onAllow: {}
                )
                .padding(.top, SurfaceViewerChrome.headerHeight + 8)
            } else if !shotStatic {
                HostControlRequestOverlay(share: state.surfaceShare)
                    .padding(.top, SurfaceViewerChrome.headerHeight + 8)
            }
        }
        .overlay {
            if previewPaletteOpen || paletteNav.isOpen, let spot = controller.openSpot() {
                let targetName = spot.tile.computer?.entry.name ?? ActiveActors.shortName(for: spot.tile.actor.name)
                let contract = SurfaceCapabilityContract.resolve(
                    for: spot.tile,
                    targetName: targetName,
                    hasPeople: !spot.people.isEmpty || !spot.tile.isComputer,
                    hasPinnedDrawings: !controller.drawings(for: spot.tile).isEmpty,
                    isRoomShareActive: state.surfaceShare.isSharing
                )
                let binding = previewPaletteOpen
                    ? Binding.constant(SurfacePaletteNavigationState(isOpen: true, activeSubViewID: previewPaletteSubViewID))
                    : $paletteNav
                ZStack {
                    Color.black.opacity(0.24)
                        .onTapGesture { paletteNav.isOpen = false; paletteNav.activeSubViewID = nil }
                    SurfaceCommandPaletteView(
                        contract: contract,
                        surfaceKey: spot.tile.surfaceID,
                        targetID: spot.tile.actor.id,
                        service: paletteService,
                        nav: binding,
                        activeAttentionDevice: state.activeAttentionDevice,
                        onClose: { paletteNav.isOpen = false; paletteNav.activeSubViewID = nil }
                    )
                }
                .transition(.opacity)
            }
        }
        .background {
            if controller.openSpot() != nil && !shotStatic {
                Button("") {
                    if paletteNav.isOpen {
                        paletteNav.isOpen = false
                        paletteNav.activeSubViewID = nil
                    } else {
                        paletteNav.open()
                    }
                }
                .keyboardShortcut("k", modifiers: .command)
                .opacity(0.001)
                .accessibilityHidden(true)
            }
        }
        .overlay {
            if controller.makingNew {
                ZStack {
                    Color.black.opacity(0.35).onTapGesture { controller.makingNew = false }
                    NewDesktopCard(actors: strip.visible, avatarKeys: avatarKeys, suggested: controller.nextOwner(strip.visible)?.id) { name, owner in
                        controller.newDesktop(name: name, owner: owner)
                    } cancel: {
                        controller.makingNew = false
                    }
                }
                .transition(.opacity)
            }
        }
        .animation(Theme.Motion.overlayEnter, value: controller.makingNew)
        .ignoresSafeArea(.container, edges: .top)
    }

    @ViewBuilder
    private func opened(_ spot: WallSpot) -> some View {
        if spot.tile.isComputer, let computer = spot.tile.computer {
            ComputerCard(
                spot: spot,
                computer: computer,
                state: state,
                controller: controller,
                avatarKeys: avatarKeys,
                initialDrawing: initialDrawing,
                initialControlling: initialControlling,
                initialDraftStrokes: initialDraftStrokes
            )
        } else {
            actorTile(spot)
        }
    }

    private func actorTile(_ spot: WallSpot) -> some View {
        let tile = spot.tile, actor = tile.actor
        return ActorSurfaceTileView(
            actor: actor,
            tile: tile,
            place: DesktopWall.name(spot, from: .everyone).place,
            avatarKey: avatarKeys[actor.id] ?? PopoverView.avatarIdentityKey(for: actor),
            attachment: controller.attachments[actor.id],
            availableWindows: controller.availableWindows,
            canGiveDesktop: controller.canOpenDesktops && tile.desktop == nil && tile.shared == nil,
            screenRecordingGranted: controller.screenRecordingGranted,
            steppedIn: controller.steppedIn || initialControlling,
            cursors: controller.cursors,
            pinnedDrawings: controller.drawings(for: tile),
            authorName: controller.localAuthorName,
            initialDrawing: initialDrawing,
            initialDraftStrokes: initialDraftStrokes,
            onTalk: { text, imageData in
                if let imageData, !imageData.isEmpty {
                    return await state.sendQuickDrop(to: actor, text: text, strokes: [], imageData: imageData)
                }
                return await state.steerActor(actor, text: text)
            },
            onSendDrawing: { strokes in
                let serialized = strokes.map { $0.serialized(authorID: controller.localAuthorID, authorName: controller.localAuthorName) }
                controller.pinDrawing(for: tile, strokes: strokes)
                if let computer = tile.computer, !computer.entry.isThisMac {
                    return await state.sendComputerDrawing(on: computer, people: [actor], strokes: serialized)
                }
                return await state.sendQuickDrop(to: actor, text: "", strokes: serialized, imageData: nil)
            },
            onKnock: {
                if let computer = tile.computer, !computer.entry.isThisMac {
                    return await state.knockOnComputer(computer, people: [actor])
                }
                return await state.knockActor(actor)
            },
            onClearDrawing: { id in controller.clearDrawing(id: id, for: tile) },
            onClearAllDrawings: { controller.clearAllDrawings(for: tile) },
            onInput: { controller.input($0, at: $1, $2, on: tile) },
            onStepIn: { controller.steppedIn ? controller.handBack() : controller.stepIn() },
            onHandBack: {
                controller.handBack()
                tile.shared?.onHandBackControl?()
            },
            onGiveDesktop: {
                let id = controller.newDesktop(name: ActiveActors.shortName(for: actor.name), owner: actor)
                controller.focusDesktop(id)
            },
            onCloseDesktop: { tile.desktop.map { controller.closeDesktop($0.id) } },
            windowsHere: { tile.desktop.map { controller.windows(on: $0.id) } ?? [] },
            onTakeBack: { window in
                guard let id = tile.desktop?.id else { return }
                Task { await controller.takeBack(window, from: id) }
            },
            onAttachWindow: { candidate in
                _ = controller.attachWindow(candidate, for: actor)
            },
            onDetachSurface: {
                controller.detachSurface(for: actor.id)
            },
            onRefreshWindows: {
                Task { await controller.refreshAvailableWindows() }
            }
        )
    }

    private func header(isOpen: Bool) -> some View {
        HStack(spacing: Theme.Space.s8) {
            Spacer().frame(width: SurfaceViewerChrome.trafficLightLeadingClearance)
            if isOpen {
                ScreenLookTactileButton(symbol: "chevron.left", variant: .subtle, tooltip: "Back", accessibilityLabelText: "Back to every screen") {
                    controller.showWall()
                }
                .keyboardShortcut(controller.steppedIn ? nil : KeyboardShortcut.cancelAction)
                if let trouble = controller.lastInputStatus {
                    Text(trouble).font(T.callout).foregroundStyle(P.hold).lineLimit(1)
                }
                Spacer(minLength: Theme.Space.s8)
                keptOut
            } else {
                if controller.chosenActorIDs.isEmpty {
                    ScreenLookSegmentedControl(
                        selection: Binding(get: { controller.order }, set: { side in withAnimation(Theme.Motion.snappy) { controller.order = side } }),
                        options: WallOrder.allCases.map { SegmentOption(value: $0, label: $0.title) }, accessibilityLabel: "Look from"
                    )
                    .frame(width: 204)
                } else {
                    ScreenLookTactileButton(title: "Show everyone", variant: .subtle) {
                        controller.chosenActorIDs = []
                        controller.showWall()
                    }
                }
                Spacer(minLength: Theme.Space.s8)
                keptOut
                ScreenLookSearchField(prompt: "Search", text: $controller.query, isStatic: shotStatic, height: ScreenLookControlMetrics.height)
                    .frame(maxWidth: 200)
                if controller.canOpenDesktops {
                    ScreenLookTactileButton(title: "New", symbol: "plus") { controller.makingNew = true }
                        .keyboardShortcut("n")
                }
            }
        }
        .padding(.trailing, Theme.Space.s12)
        .frame(height: SurfaceViewerChrome.headerHeight)
        .background(TakesTheWindow())
    }

    /// The person looks for this window in their film or their screenshot, and it isn't there. This says so before they wonder.
    @ViewBuilder
    private var keptOut: some View {
        if let keptOut = controller.keptOut {
            ViewThatFits(in: .horizontal) {
                Label(keptOut.words, systemImage: "eye.slash").lineLimit(1)
                Image(systemName: "eye.slash").accessibilityLabel(keptOut.words)
            }
            .font(T.callout).foregroundStyle(P.ink2)
            .xdiveTooltip(keptOut.why)
        }
    }
}

/// The header takes the window along. Everywhere else a drag moves what is under the pointer.
private struct TakesTheWindow: NSViewRepresentable {
    final class Handle: NSView {
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
        override func mouseDown(with event: NSEvent) { window?.performDrag(with: event) }
    }
    func makeNSView(context: Context) -> Handle { Handle() }
    func updateNSView(_ view: Handle, context: Context) {}
}

// MARK: - AppKit First-Mouse Direct-on-Surface Drawing Input View

/// Captures pointer drags directly over an actor's live surface preview in normalized `0...1` coordinates.
/// Overrides `mouseDownCanMoveWindow` to `false` and `acceptsFirstMouse` to `true` so drawing NEVER
/// drags the floating panel and NEVER hijacks the user's main desktop screen.
final class SurfaceDrawInputNSView: NSView {
    var onBegin: ((CGPoint) -> Void)?
    var onDrag: ((CGPoint) -> Void)?
    var onEnd: (() -> Void)?
    var onEscape: (() -> Void)?

    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override var acceptsFirstResponder: Bool { true }

    override func resetCursorRects() {
        super.resetCursorRects()
        addCursorRect(bounds, cursor: .crosshair)
    }

    private func normalizedPoint(for event: NSEvent) -> CGPoint {
        let local = convert(event.locationInWindow, from: nil)
        let w = max(1, bounds.width)
        let h = max(1, bounds.height)
        let nx = min(1, max(0, local.x / w))
        // Convert AppKit bottom-left Y into top-left SwiftUI Canvas Y.
        let ny = min(1, max(0, 1.0 - (local.y / h)))
        return CGPoint(x: nx, y: ny)
    }

    override func mouseDown(with event: NSEvent) {
        onBegin?(normalizedPoint(for: event))
    }

    override func mouseDragged(with event: NSEvent) {
        onDrag?(normalizedPoint(for: event))
    }

    override func mouseUp(with event: NSEvent) {
        onEnd?()
    }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 { // Escape
            onEscape?()
            return
        }
        super.keyDown(with: event)
    }
}

struct SurfaceDrawInputOverlay: NSViewRepresentable {
    let onBegin: (CGPoint) -> Void
    let onDrag: (CGPoint) -> Void
    let onEnd: () -> Void
    let onEscape: () -> Void

    func makeNSView(context: Context) -> SurfaceDrawInputNSView {
        let view = SurfaceDrawInputNSView(frame: .zero)
        view.onBegin = onBegin
        view.onDrag = onDrag
        view.onEnd = onEnd
        view.onEscape = onEscape
        return view
    }

    func updateNSView(_ nsView: SurfaceDrawInputNSView, context: Context) {
        nsView.onBegin = onBegin
        nsView.onDrag = onDrag
        nsView.onEnd = onEnd
        nsView.onEscape = onEscape
    }
}

// MARK: - Shared Canonical Drawing Canvas, Author Attribution Pills, Floating Capsule Dock & Talk Composer

/// Renders freehand normalized `0...1` strokes cleanly over any screen surface or thumbnail.
struct SurfaceStrokesCanvas: View {
    let strokes: [SurfaceDrawingStroke]
    var lineScale: CGFloat = 1.0

    var body: some View {
        Canvas { context, size in
            guard size.width > 1, size.height > 1 else { return }
            for stroke in strokes {
                guard !stroke.points.isEmpty else { continue }
                let color = SurfaceDrawingState.color(forHex: stroke.colorHex)
                let width = max(1.2, stroke.lineWidth * lineScale)
                if stroke.points.count == 1, let only = stroke.points.first {
                    let pt = CGPoint(x: only.x * size.width, y: only.y * size.height)
                    let r = width * 0.75
                    context.fill(
                        Path(ellipseIn: CGRect(x: pt.x - r, y: pt.y - r, width: r * 2, height: r * 2)),
                        with: .color(color)
                    )
                    continue
                }
                var path = Path()
                for (idx, pt) in stroke.points.enumerated() {
                    let mapped = CGPoint(x: pt.x * size.width, y: pt.y * size.height)
                    if idx == 0 {
                        path.move(to: mapped)
                    } else {
                        path.addLine(to: mapped)
                    }
                }
                context.stroke(
                    path,
                    with: .color(color),
                    style: StrokeStyle(lineWidth: width, lineCap: .round, lineJoin: .round)
                )
            }
        }
    }
}

/// Renders all pinned drawings for a screen. Wall thumbnails render clean strokes ONLY (`showsAuthorTags = false`);
/// opened screens show one whisper-quiet clamped author pill per drawing group with hover `×` clear.
struct SurfacePinnedDrawingsView: View {
    let drawings: [PinnedSurfaceDrawing]
    var showsAuthorTags: Bool = true
    var lineScale: CGFloat = 1.0
    var onClearDrawing: ((UUID) -> Void)? = nil

    var body: some View {
        ZStack(alignment: .topLeading) {
            SurfaceStrokesCanvas(strokes: drawings.flatMap(\.strokes), lineScale: lineScale)
                .allowsHitTesting(false)

            if showsAuthorTags, !drawings.isEmpty {
                GeometryReader { geo in
                    ForEach(drawings) { drawing in
                        PinnedDrawingAuthorPill(
                            drawing: drawing,
                            canvasSize: geo.size,
                            onClear: onClearDrawing.map { clear in { clear(drawing.id) } }
                        )
                    }
                }
            }
        }
    }
}

/// Whisper-quiet author attribution pill: `11px` medium (`"You"` / `"Sam"`), `5px` ink dot on left,
/// subtle warm backing, strictly clamped `>= 8pt` from all 4 canvas edges, hover reveals `×` clear button.
private struct PinnedDrawingAuthorPill: View {
    let drawing: PinnedSurfaceDrawing
    let canvasSize: CGSize
    let onClear: (() -> Void)?

    @Environment(\.colorScheme) private var scheme
    @ViewState private var hovered = false
    @ViewState private var pillSize = CGSize(width: 64, height: 22)

    var body: some View {
        let dark = scheme == .dark
        let origin = SurfaceDrawingLayout.authorTagOrigin(
            for: drawing.strokes,
            in: canvasSize,
            pillSize: pillSize,
            inset: 8
        )
        let shape = RoundedRectangle(cornerRadius: 6, style: .continuous)
        let backing = dark
            ? Color(.sRGB, red: 0.078, green: 0.078, blue: 0.086, opacity: 0.78)
            : Color(.sRGB, red: 1.0, green: 0.992, blue: 0.957, opacity: 0.92)
        let ink = dark
            ? Color(.sRGB, red: 0.97, green: 0.96, blue: 0.94, opacity: 0.96)
            : Color(.sRGB, red: 0.098, green: 0.098, blue: 0.098, opacity: 0.92)
        let swatch = SurfaceDrawingState.color(forHex: drawing.colorHex)
        let isWhiteSwatch = drawing.colorHex.caseInsensitiveCompare("#FFFFFF") == .orderedSame

        HStack(spacing: 5) {
            Circle()
                .fill(swatch)
                .frame(width: 5, height: 5)
                .overlay {
                    if isWhiteSwatch && !dark {
                        Circle().strokeBorder(Color.black.opacity(0.35), lineWidth: 0.5)
                    }
                }
            Text(drawing.authorName)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(ink)
                .lineLimit(1)
            if hovered, let onClear {
                Button(action: onClear) {
                    Image(systemName: "xmark")
                        .font(.system(size: 8.5, weight: .semibold))
                        .foregroundStyle(ink.opacity(0.75))
                        .frame(width: 14, height: 14)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Clear drawing by \(drawing.authorName)")
            }
        }
        .padding(.horizontal, 7)
        .padding(.vertical, 3.5)
        .background(shape.fill(backing))
        .overlay(shape.strokeBorder(dark ? Color.white.opacity(0.12) : Color.black.opacity(0.10), lineWidth: 0.5))
        .shadow(color: .black.opacity(dark ? 0.28 : 0.08), radius: 4, y: 1)
        .onGeometryChange(for: CGSize.self, of: \.size) { size in
            if size.width > 1, size.height > 1 { pillSize = size }
        }
        .position(x: origin.x + pillSize.width / 2, y: origin.y + pillSize.height / 2)
        .onHover { hovered = $0 }
        .contextMenu {
            if let onClear {
                Button("Clear drawing by \(drawing.authorName)", role: .destructive, action: onClear)
            }
        }
        .xdiveTooltip("Drawn by \(drawing.authorName)")
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Drawn by \(drawing.authorName)")
    }
}

/// Shared Brand-locked warm tactile studio capsule dock for active direct-on-screen drawing.
/// Enforces `one-primary` discipline: `Cancel` when empty; `Cancel` + ONE primary `Send drawing` once a stroke lands.
struct SurfaceDrawDockBar: View {
    @Binding var drawingState: SurfaceDrawingState
    var sending: Bool = false
    let onCancel: () -> Void
    let onSend: () -> Void

    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let dark = scheme == .dark
        let capsuleFill = dark
            ? Color(.sRGB, red: 0.11, green: 0.11, blue: 0.122, opacity: 0.96) // #1C1C1F
            : Color(.sRGB, red: 1.0, green: 0.992, blue: 0.957, opacity: 0.98) // #FFFDF4 Warm Ivory
        let rim = dark
            ? Color.white.opacity(0.14)
            : Color.black.opacity(0.10)

        HStack(spacing: Theme.Space.s8) {
            HStack(spacing: 6) {
                ForEach(SurfaceDrawingState.swatches) { swatch in
                    let selected = drawingState.selectedColorHex.caseInsensitiveCompare(swatch.hex) == .orderedSame
                    Button {
                        drawingState.selectedColorHex = swatch.hex
                    } label: {
                        Circle()
                            .fill(SurfaceDrawingState.color(forHex: swatch.hex))
                            .frame(width: 14, height: 14)
                            .overlay {
                                if swatch.needsDarkRing {
                                    Circle().strokeBorder(Color.black.opacity(dark ? 0.35 : 0.28), lineWidth: 0.75)
                                }
                            }
                            .padding(2.5)
                            .overlay {
                                if selected {
                                    Circle().strokeBorder(dark ? Color.white.opacity(0.92) : P.ink.opacity(0.85), lineWidth: 1.5)
                                }
                            }
                            .frame(width: 22, height: 22)
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .xdiveTooltip(swatch.label)
                    .accessibilityLabel(swatch.label)
                    .accessibilityAddTraits(selected ? .isSelected : [])
                }
            }

            Divider().frame(height: 14)

            ScreenLookTactileButton(
                symbol: "arrow.uturn.backward",
                variant: .subtle,
                tooltip: "Undo stroke",
                accessibilityLabelText: "Undo stroke"
            ) {
                drawingState.undo()
            }
            .disabledWhen(!drawingState.hasStrokes)

            ScreenLookTactileButton(
                symbol: "trash",
                variant: .subtle,
                tooltip: "Clear strokes",
                accessibilityLabelText: "Clear strokes"
            ) {
                drawingState.clear()
            }
            .disabledWhen(!drawingState.hasStrokes)

            Divider().frame(height: 14)

            ScreenLookTactileButton(
                title: "Cancel",
                variant: .subtle,
                tooltip: "Cancel drawing (Esc)",
                tooltipShortcut: "Esc",
                accessibilityLabelText: "Cancel drawing",
                action: onCancel
            )

            if drawingState.hasStrokes {
                ScreenLookTactileButton(
                    title: sending ? "Sending…" : "Send drawing",
                    variant: .primary,
                    accessibilityLabelText: "Send drawing",
                    action: onSend
                )
                .disabledWhen(sending)
            }
        }
        .padding(.horizontal, Theme.Space.s12)
        .padding(.vertical, 6)
        .background(Capsule().fill(capsuleFill))
        .overlay(Capsule().strokeBorder(rim, lineWidth: 1))
        .shadow(color: .black.opacity(dark ? 0.45 : 0.14), radius: 16, y: 6)
    }
}

/// Shared clean borderless talk composer row (`ScreenLookTextField` + optional photo attach/paste + ONE `Send` button).
struct SurfaceTalkComposerRow: View {
    let prompt: String
    @Binding var text: String
    @Binding var attachedImageData: Data?
    @Binding var attachedImagePreview: NSImage?
    var sending: Bool
    var allowsPhoto: Bool = true
    let onSend: () -> Void

    private var canSend: Bool {
        !sending && (!text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || (attachedImageData?.isEmpty == false))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Space.s6) {
            HStack(spacing: Theme.Space.s6) {
                ScreenLookTextField(
                    placeholder: prompt,
                    text: $text,
                    height: ScreenLookControlMetrics.height,
                    cornerRadius: 8
                ) {
                    if canSend { onSend() }
                }
                .disabled(sending)

                if allowsPhoto {
                    ScreenLookTactileButton(
                        symbol: "photo",
                        variant: .subtle,
                        isActive: attachedImageData != nil,
                        tooltip: "Attach photo",
                        accessibilityLabelText: "Attach photo"
                    ) {
                        pickImage()
                    }

                    ScreenLookTactileButton(
                        symbol: "doc.on.clipboard",
                        variant: .subtle,
                        tooltip: "Paste image",
                        accessibilityLabelText: "Paste image"
                    ) {
                        pasteImage()
                    }
                }

                ScreenLookTactileButton(
                    title: sending ? "…" : "Send",
                    variant: .primary,
                    action: onSend
                )
                .disabledWhen(!canSend)
            }

            if let preview = attachedImagePreview {
                HStack(spacing: Theme.Space.s6) {
                    Image(nsImage: preview)
                        .resizable()
                        .scaledToFill()
                        .frame(width: 28, height: 28)
                        .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
                    Text("Image attached")
                        .font(T.caption)
                        .foregroundStyle(P.ink2)
                    Spacer(minLength: 4)
                    ScreenLookTactileButton(
                        symbol: "xmark",
                        variant: .subtle,
                        accessibilityLabelText: "Remove attached image"
                    ) {
                        attachedImageData = nil
                        attachedImagePreview = nil
                    }
                }
                .padding(.horizontal, Theme.Space.s8)
                .padding(.vertical, 4)
                .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(P.glassWell))
            }
        }
    }

    private func pickImage() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.png, .jpeg, .webP, .gif, .tiff]
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK,
              let url = panel.url,
              let raw = try? Data(contentsOf: url),
              let image = NSImage(data: raw) else {
            return
        }
        attachedImageData = raw
        attachedImagePreview = image
    }

    private func pasteImage() {
        let pb = NSPasteboard.general
        if let png = pb.data(forType: .png), let img = NSImage(data: png) {
            attachedImageData = png
            attachedImagePreview = img
            return
        }
        if let tiff = pb.data(forType: .tiff),
           let rep = NSBitmapImageRep(data: tiff),
           let png = rep.representation(using: .png, properties: [:]),
           let img = NSImage(data: png) {
            attachedImageData = png
            attachedImagePreview = img
        }
    }
}

// MARK: - Shared Surface Control Cue, Rim Style & DATA-Driven Action Dock (`surface.capabilities.v1`)

/// Canonical physical rim language: warm ethös Gold for `Draw`, calm Cobalt/Marine for `Control`.
enum SurfaceCanvasRim {
    static func drawRim(dark: Bool) -> Color {
        Color(.sRGB, red: 1.0, green: 0.776, blue: 0.161, opacity: dark ? 0.62 : 0.78)
    }

    static func controlRim(dark: Bool, isHouse: Bool) -> Color {
        if dark && !isHouse {
            return Color(.sRGB, red: 0.176, green: 0.420, blue: 0.894, opacity: 0.88) // #2D6BE4
        }
        return Color(.sRGB, red: 0.125, green: 0.349, blue: 0.518, opacity: 0.88) // #205984
    }

    static func controlDot(dark: Bool, isHouse: Bool) -> Color {
        if dark && !isHouse {
            return Color(.sRGB, red: 0.176, green: 0.420, blue: 0.894) // #2D6BE4
        }
        return Color(.sRGB, red: 0.125, green: 0.349, blue: 0.518) // #205984
    }
}

/// Whisper-quiet floating studio cue anchored centered above the bottom edge of a controlled screen.
struct SurfaceControlCuePill: View {
    let targetName: String

    @Environment(\.colorScheme) private var scheme
    @Environment(\.popoverLookOverride) private var lookOverride
    @ObservedObject private var lookStore = PopoverLookStore.shared

    var body: some View {
        let dark = scheme == .dark
        let isHouse = (lookOverride ?? lookStore.selectedID) == PopoverLookStore.houseID
        let backing = dark
            ? Color(.sRGB, red: 0.11, green: 0.11, blue: 0.122, opacity: 0.88) // #1C1C1F @ 88%
            : Color(.sRGB, red: 1.0, green: 0.992, blue: 0.957, opacity: 0.92) // #FFFDF4 @ 92%
        let rim = dark ? Color.white.opacity(0.14) : Color.black.opacity(0.10)
        let ink = dark
            ? Color(.sRGB, red: 0.97, green: 0.96, blue: 0.94, opacity: 0.96)
            : Color(.sRGB, red: 0.098, green: 0.098, blue: 0.098, opacity: 0.92)

        HStack(spacing: 6) {
            Circle()
                .fill(SurfaceCanvasRim.controlDot(dark: dark, isHouse: isHouse))
                .frame(width: 5, height: 5)
            Text("Controlling \(targetName) · Press Esc twice to stop")
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(ink)
                .lineLimit(1)
        }
        .padding(.horizontal, 11)
        .padding(.vertical, 5)
        .background(Capsule().fill(backing))
        .overlay(Capsule().strokeBorder(rim, lineWidth: 1))
        .shadow(color: .black.opacity(dark ? 0.36 : 0.10), radius: 10, y: 3)
        .allowsHitTesting(false)
        .accessibilityLabel("Controlling \(targetName). Press Escape twice to stop.")
    }
}

/// Guest pending control button (`Requested…` with subtle cobalt dot; clicking cancels per Brand lock #1).
struct SurfacePendingControlButton: View {
    let title: String
    let tooltip: String
    let action: () -> Void

    @Environment(\.colorScheme) private var scheme
    @Environment(\.popoverLookOverride) private var lookOverride
    @ObservedObject private var lookStore = PopoverLookStore.shared
    @ViewState private var hovered = false

    var body: some View {
        let dark = scheme == .dark
        let isHouse = (lookOverride ?? lookStore.selectedID) == PopoverLookStore.houseID
        let dot = SurfaceCanvasRim.controlDot(dark: dark, isHouse: isHouse)
        let fill = hovered
            ? (dark ? Color.white.opacity(0.11) : Color.black.opacity(0.07))
            : (dark ? Color.white.opacity(0.06) : Color.black.opacity(0.04))
        let rim = dark ? Color.white.opacity(0.12) : Color.black.opacity(0.09)

        Button(action: action) {
            HStack(spacing: 6) {
                Circle()
                    .fill(dot)
                    .frame(width: 5.5, height: 5.5)
                Text(title)
                    .font(T.callout.weight(.medium))
                    .foregroundStyle(P.ink)
                    .lineLimit(1)
            }
            .padding(.horizontal, 10)
            .frame(height: ScreenLookControlMetrics.height)
            .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(fill))
            .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(rim, lineWidth: 1))
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
        .xdiveTooltip(tooltip)
        .accessibilityLabel(tooltip)
    }
}

/// Non-hijacking host approval card for incoming friend control requests (H10 / H12 BiometricGate / H13 30s stranger cooldown).
struct HostControlRequestCard: View {
    let request: HostControlRequest
    /// Optional fixed clock for deterministic fixture renders (`EveryScreenPictures`).
    var staticNow: Date? = nil
    let onDecline: () -> Void
    let onAllow: () -> Void

    @Environment(\.colorScheme) private var scheme
    @ViewState private var now = Date()

    private let timer = Timer.publish(every: 1, on: .main, in: .common).autoconnect()

    var body: some View {
        let dark = scheme == .dark
        let clock = staticNow ?? now
        let remaining = request.remainingCooldownSeconds(at: clock)
        let canAllow = remaining == 0
        let fill = dark
            ? Color(.sRGB, red: 0.11, green: 0.11, blue: 0.122, opacity: 0.96) // #1C1C1F
            : Color(.sRGB, red: 1.0, green: 0.992, blue: 0.957, opacity: 0.98) // #FFFDF4
        let rim = dark ? Color.white.opacity(0.14) : Color.black.opacity(0.10)
        let amber = dark
            ? Color(.sRGB, red: 0.97, green: 0.72, blue: 0.18)
            : Color(.sRGB, red: 0.68, green: 0.42, blue: 0.04)

        VStack(alignment: .leading, spacing: Theme.Space.s8) {
            Text("\(request.displayName) wants to control your screen")
                .font(T.headline)
                .foregroundStyle(P.ink)
                .fixedSize(horizontal: false, vertical: true)

            if request.isStranger {
                HStack(spacing: 5) {
                    Image(systemName: "exclamationmark.circle.fill")
                        .font(.system(size: 11, weight: .semibold))
                    Text(HostControlSafety.strangerWarning)
                        .font(T.caption.weight(.medium))
                }
                .foregroundStyle(amber)
            }

            Text(HostControlSafety.h10Disclosure)
                .font(.system(size: 11.5))
                .foregroundStyle(P.ink2)
                .fixedSize(horizontal: false, vertical: true)

            HStack(spacing: Theme.Space.s8) {
                Spacer(minLength: 0)
                ScreenLookTactileButton(
                    title: "Not now",
                    variant: .secondary,
                    accessibilityLabelText: "Decline \(request.displayName)'s control request",
                    action: onDecline
                )
                ScreenLookTactileButton(
                    title: canAllow ? "Allow" : "Allow (\(remaining)s)",
                    symbol: canAllow ? "touchid" : nil,
                    variant: .primary,
                    accessibilityLabelText: canAllow
                        ? "Allow \(request.displayName) to control your screen"
                        : "Allow available in \(remaining) seconds",
                    action: onAllow
                )
                .disabledWhen(!canAllow)
            }
            .padding(.top, 2)
        }
        .padding(Theme.Space.s12)
        .frame(width: 328, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(fill))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(rim, lineWidth: 1))
        .shadow(color: .black.opacity(dark ? 0.45 : 0.14), radius: 18, y: 6)
        .onReceive(timer) { tick in
            guard staticNow == nil else { return }
            now = tick
        }
    }
}

/// Whisper-quiet host top pill shown while a friend has live control (Brand lock #3: `Esc×2` + inline `Stop`).
struct HostActiveControlBanner: View {
    let controller: ActiveGuestController
    let onStop: () -> Void

    @Environment(\.colorScheme) private var scheme
    @Environment(\.popoverLookOverride) private var lookOverride
    @ObservedObject private var lookStore = PopoverLookStore.shared

    var body: some View {
        let dark = scheme == .dark
        let isHouse = (lookOverride ?? lookStore.selectedID) == PopoverLookStore.houseID
        let backing = dark
            ? Color(.sRGB, red: 0.11, green: 0.11, blue: 0.122, opacity: 0.92)
            : Color(.sRGB, red: 1.0, green: 0.992, blue: 0.957, opacity: 0.95)
        let rim = dark ? Color.white.opacity(0.14) : Color.black.opacity(0.10)
        let ink = dark
            ? Color(.sRGB, red: 0.97, green: 0.96, blue: 0.94, opacity: 0.96)
            : Color(.sRGB, red: 0.098, green: 0.098, blue: 0.098, opacity: 0.92)

        HStack(spacing: 8) {
            Circle()
                .fill(SurfaceCanvasRim.controlDot(dark: dark, isHouse: isHouse))
                .frame(width: 5.5, height: 5.5)
            Text("\(controller.displayName) is controlling your screen · Press Esc twice")
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(ink)
                .lineLimit(1)
            Button(action: onStop) {
                Text("Stop")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(ink)
                    .padding(.horizontal, 9)
                    .padding(.vertical, 3)
                    .background(Capsule().fill(dark ? Color.white.opacity(0.13) : Color.black.opacity(0.08)))
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Stop \(controller.displayName) from controlling your screen")
        }
        .padding(.leading, 11)
        .padding(.trailing, 6)
        .padding(.vertical, 5)
        .background(Capsule().fill(backing))
        .overlay(Capsule().strokeBorder(rim, lineWidth: 1))
        .shadow(color: .black.opacity(dark ? 0.38 : 0.12), radius: 12, y: 4)
    }
}

private struct HostControlRequestOverlay: View {
    @ObservedObject var share: LiveSurfaceShareController

    var body: some View {
        if let request = share.pendingControlRequest {
            HostControlRequestCard(
                request: request,
                onDecline: { share.declinePendingControlRequest() },
                onAllow: { Task { @MainActor in _ = await share.approvePendingControlRequest() } }
            )
            .transition(.opacity.combined(with: .move(edge: .bottom)))
        }
    }
}

private struct HostControlActiveOverlay: View {
    @ObservedObject var share: LiveSurfaceShareController

    var body: some View {
        if let active = share.activeGuestController {
            HostActiveControlBanner(controller: active) {
                Task { @MainActor in await share.stopGuestControl() }
            }
            .transition(.opacity.combined(with: .move(edge: .top)))
        }
    }
}

/// ONE DATA-driven surface footer dock shared by `ComputerCard` (`Mac 2`), `ActorSurfaceTileView`
/// (`Crokon on Mac 2`, local desktops, and friend shared screens). Renders 3–4 calm plain-word primary
/// controls from `SurfaceCapabilityContract` + ONE contextual `...` menu for overflow items.
struct SurfaceActionDock<ExtraMenuContent: View>: View {
    let contract: SurfaceCapabilityContract
    let isControlling: Bool
    let isDrawing: Bool
    let isTalking: Bool
    let knockedRecently: Bool
    let hasExtraMenuItems: Bool
    let onAction: (String) -> Void
    @ViewBuilder let extraMenuContent: () -> ExtraMenuContent
    @Environment(\.openSurfacePalette) private var openSurfacePalette

    var body: some View {
        let showOverflowMenu = !contract.overflowActions.isEmpty || !contract.paletteCommands.isEmpty || hasExtraMenuItems
        HStack(spacing: Theme.Space.s6) {
            ForEach(contract.primaryActions) { action in
                primaryButton(for: action)
            }

            if showOverflowMenu {
                Menu {
                    if !contract.paletteCommands.isEmpty {
                        Button("More actions…") { openSurfacePalette() }
                        if !contract.overflowActions.isEmpty || hasExtraMenuItems {
                            Divider()
                        }
                    }
                    ForEach(contract.overflowActions) { action in
                        if action.id == "clear_drawings" {
                            Button(action.label, role: .destructive) { onAction(action.id) }
                        } else {
                            Button(action.id == "knock" && knockedRecently ? (action.activeLabel ?? "Knocked") : action.label) {
                                onAction(action.id)
                            }
                        }
                    }
                    if !contract.overflowActions.isEmpty && hasExtraMenuItems {
                        Divider()
                    }
                    extraMenuContent()
                } label: {
                    Image(systemName: "ellipsis")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(P.ink2)
                        .frame(width: ScreenLookControlMetrics.height, height: ScreenLookControlMetrics.height)
                        .contentShape(Rectangle())
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .accessibilityLabel("More for \(contract.targetDisplayName)")
            }
        }
    }

    @ViewBuilder
    private func primaryButton(for action: SurfaceCapabilityAction) -> some View {
        switch action.id {
        case "control":
            ScreenLookTactileButton(
                title: isControlling ? (action.activeLabel ?? "Hand back") : action.label,
                symbol: isControlling ? (action.activeSymbol ?? "arrow.uturn.backward") : action.symbol,
                variant: isControlling ? .primary : .subtle,
                tooltip: isControlling ? "Stop controlling \(contract.targetDisplayName) (Esc twice)" : action.tooltip,
                accessibilityLabelText: isControlling ? "Hand back \(contract.targetDisplayName)" : "Control \(contract.targetDisplayName)"
            ) {
                onAction(action.id)
            }
        case "request_control":
            ScreenLookTactileButton(
                title: action.label,
                symbol: action.symbol,
                variant: .subtle,
                tooltip: action.tooltip,
                accessibilityLabelText: "Request control of \(contract.targetDisplayName)"
            ) {
                onAction(action.id)
            }
        case "cancel_control_request":
            SurfacePendingControlButton(
                title: action.label,
                tooltip: action.tooltip ?? "Waiting for \(contract.targetDisplayName) · Click to cancel"
            ) {
                onAction(action.id)
            }
        case "draw":
            ScreenLookTactileButton(
                title: action.label,
                symbol: action.symbol,
                variant: .subtle,
                isActive: isDrawing,
                tooltip: action.tooltip,
                accessibilityLabelText: action.tooltip ?? action.label
            ) {
                onAction(action.id)
            }
        case "talk":
            ScreenLookTactileButton(
                title: action.label,
                symbol: action.symbol,
                variant: .subtle,
                isActive: isTalking,
                tooltip: action.tooltip,
                accessibilityLabelText: action.tooltip ?? action.label
            ) {
                onAction(action.id)
            }
        case "knock":
            ScreenLookTactileButton(
                title: knockedRecently ? (action.activeLabel ?? "Knocked") : action.label,
                symbol: knockedRecently ? (action.activeSymbol ?? "checkmark") : action.symbol,
                variant: .subtle,
                isActive: knockedRecently,
                tint: knockedRecently ? P.landed : nil,
                tooltip: action.tooltip,
                accessibilityLabelText: knockedRecently ? "Knocked on \(contract.targetDisplayName)" : (action.tooltip ?? action.label)
            ) {
                onAction(action.id)
            }
        case "give_desktop":
            ScreenLookTactileButton(
                title: action.label,
                symbol: action.symbol,
                variant: .primary,
                tooltip: action.tooltip,
                accessibilityLabelText: action.label
            ) {
                onAction(action.id)
            }
        default:
            ScreenLookTactileButton(
                title: action.label,
                symbol: action.symbol,
                variant: .subtle,
                tooltip: action.tooltip,
                accessibilityLabelText: action.label
            ) {
                onAction(action.id)
            }
        }
    }
}

// MARK: - One picture, open: control, draw, talk, or knock through ONE canonical SurfaceActionDock

struct ActorSurfaceTileView: View {
    let actor: ActorSeen
    let tile: SurfaceTile
    /// "on Mac 2"
    let place: String?
    let avatarKey: String
    let attachment: ActorSurfaceAttachment?
    let availableWindows: [ActorSurfaceWindowCandidate]
    let canGiveDesktop: Bool
    let screenRecordingGranted: Bool
    /// The person has the hands here.
    let steppedIn: Bool
    let cursors: LiveCursors?
    var pinnedDrawings: [PinnedSurfaceDrawing] = []
    var authorName: String = "You"
    var initialDrawing: Bool = false
    var initialDraftStrokes: [SurfaceDrawingStroke] = []
    let onTalk: (String, Data?) async -> Bool
    let onSendDrawing: ([SurfaceDrawingStroke]) async -> Bool
    var onKnock: (() async -> Bool)? = nil
    var onClearDrawing: ((UUID) -> Void)? = nil
    var onClearAllDrawings: (() -> Void)? = nil
    let onInput: (SurfaceInputEventKind, CGPoint?, StepInNSView.More) -> Void
    let onStepIn: () -> Void
    var onHandBack: (() -> Void)? = nil
    let onGiveDesktop: () -> Void
    let onCloseDesktop: () -> Void
    let windowsHere: () -> [PlacedWindow]
    let onTakeBack: (PlacedWindow) -> Void
    let onAttachWindow: (ActorSurfaceWindowCandidate) -> Void
    let onDetachSurface: () -> Void
    let onRefreshWindows: () -> Void

    @Environment(\.colorScheme) private var scheme
    @Environment(\.popoverLookOverride) private var lookOverride
    @ObservedObject private var lookStore = PopoverLookStore.shared
    @ViewState private var talking: Bool = false
    @ViewState private var knockedRecently: Bool = false
    @ViewState private var draftText: String = ""
    @ViewState private var attachedImageData: Data? = nil
    @ViewState private var attachedImagePreview: NSImage? = nil
    @ViewState private var sending: Bool = false
    @ViewState private var flashNote: String? = nil
    @ViewState private var flashIsError: Bool = false
    @ViewState private var isDrawingOnSurface: Bool = false
    @ViewState private var drawingState = SurfaceDrawingState()
    @ViewState private var seededInitial = false
    @ViewState private var escMonitor: Any? = nil
    @Environment(\.popoverShotStatic) private var shotStatic

    private var isDark: Bool { scheme == .dark }
    private var isHouse: Bool { (lookOverride ?? lookStore.selectedID) == PopoverLookStore.houseID }

    private var projection: ActorHoverGlanceProjection {
        ActorHoverGlanceProjection.make(
            for: actor,
            windowTitle: tile.title,
            hasLiveThumbnail: tile.frameImage != nil || tile.shared != nil,
            hasVirtualDisplay: tile.desktop != nil
        )
    }

    private var controlTargetName: String {
        if let computer = tile.computer, !computer.entry.isThisMac { return computer.entry.name }
        return tile.desktop?.name ?? projection.spokenName
    }

    private var capabilityContract: SurfaceCapabilityContract {
        SurfaceCapabilityContract.resolve(
            for: tile,
            targetName: tile.shared != nil ? projection.spokenName : controlTargetName,
            hasPeople: tile.shared == nil,
            canGiveDesktop: canGiveDesktop,
            hasPinnedDrawings: !pinnedDrawings.isEmpty
        )
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ZStack {
                if tile.hasScreen {
                    DesktopPicture(
                        tile: tile,
                        cursors: cursors,
                        pinnedDrawings: pinnedDrawings,
                        showsAuthorTags: true,
                        onClearDrawing: onClearDrawing
                    )
                    .allowsHitTesting(!isDrawingOnSurface && !steppedIn)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    withoutAScreen
                }

                // Active unsent draft strokes directly over this screen preview.
                if drawingState.hasStrokes {
                    SurfaceStrokesCanvas(strokes: drawingState.allStrokes)
                        .allowsHitTesting(false)
                }

                // Active direct-on-surface input capture (only for this preview, never user's main desktop).
                if isDrawingOnSurface && !shotStatic {
                    SurfaceDrawInputOverlay(
                        onBegin: { pt in drawingState.beginStroke(at: pt) },
                        onDrag: { pt in drawingState.appendPoint(pt) },
                        onEnd: { drawingState.finishStroke() },
                        onEscape: { cancelDrawingMode() }
                    )
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if steppedIn && !shotStatic {
                    StepInOverlay(send: onInput, onEscapeTwice: onHandBack ?? onStepIn)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }

                // Open and only looking: one more click on an own controllable surface enters Control mode.
                if !steppedIn, !isDrawingOnSurface, tile.supportsInputRouting, !shotStatic {
                    Color.clear.contentShape(Rectangle()).onTapGesture(perform: onStepIn)
                }

                if isDrawingOnSurface {
                    SurfaceDrawDockBar(
                        drawingState: $drawingState,
                        sending: sending,
                        onCancel: { cancelDrawingMode() },
                        onSend: { submitDrawing() }
                    )
                    .padding(10)
                    .frame(maxHeight: .infinity, alignment: .bottom)
                    .transition(.opacity.combined(with: .move(edge: .bottom)))
                } else if steppedIn {
                    SurfaceControlCuePill(targetName: controlTargetName)
                        .padding(.bottom, 10)
                        .frame(maxHeight: .infinity, alignment: .bottom)
                        .transition(.opacity.combined(with: .move(edge: .bottom)))
                }
            }
            .overlay {
                if isDrawingOnSurface {
                    DesktopPicture.shape
                        .strokeBorder(SurfaceCanvasRim.drawRim(dark: isDark), lineWidth: 1.5)
                        .allowsHitTesting(false)
                } else if steppedIn {
                    DesktopPicture.shape
                        .strokeBorder(SurfaceCanvasRim.controlRim(dark: isDark, isHouse: isHouse), lineWidth: 1.5)
                        .allowsHitTesting(false)
                } else if tile.hasScreen {
                    DesktopPicture.shape
                        .strokeBorder(isDark ? Color.white.opacity(0.09) : Color.black.opacity(0.07), lineWidth: 0.5)
                        .allowsHitTesting(false)
                }
            }
            .clipShape(DesktopPicture.shape)
            // The size of the picture itself, so a drawing and a click land where they were made.
            .aspectRatio(tile.bounds.streamW / tile.bounds.streamH, contentMode: .fit)
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            VStack(alignment: .leading, spacing: Theme.Space.s8) {
                HStack(spacing: Theme.Space.s8) {
                    if tile.hasScreen { face(24) }
                    VStack(alignment: .leading, spacing: 2) {
                        (Text(tile.desktop?.name ?? projection.spokenName).font(T.headline).foregroundStyle(P.ink)
                            + Text(place.map { " " + $0 } ?? "").font(T.body).foregroundStyle(P.ink3)).lineLimit(1)
                        if tile.hasScreen, let doing = DesktopWall.doing(tile) { Text(doing).font(T.callout).foregroundStyle(P.ink2).lineLimit(1) }
                    }
                    .layoutPriority(2)

                    Spacer(minLength: Theme.Space.s4)

                    SurfaceActionDock(
                        contract: capabilityContract,
                        isControlling: steppedIn,
                        isDrawing: isDrawingOnSurface,
                        isTalking: talking,
                        knockedRecently: knockedRecently,
                        hasExtraMenuItems: tile.shared == nil,
                        onAction: handleAction
                    ) {
                        if tile.shared == nil {
                            desktopAndWindowMenuItems
                        }
                    }
                    .fixedSize(horizontal: true, vertical: false)
                    .layoutPriority(1)
                }

                if talking {
                    SurfaceTalkComposerRow(
                        prompt: "Write to \(projection.spokenName)…",
                        text: $draftText,
                        attachedImageData: $attachedImageData,
                        attachedImagePreview: $attachedImagePreview,
                        sending: sending,
                        onSend: { submitTalk() }
                    )
                    .transition(.opacity.combined(with: .move(edge: .top)))
                }

                if let flashNote {
                    HStack(spacing: 5) {
                        Image(systemName: flashIsError ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                            .font(.system(size: 10.5, weight: .semibold))
                        Text(flashNote)
                            .font(T.caption)
                            .lineLimit(1)
                    }
                    .foregroundStyle(flashIsError ? P.hold : P.landed)
                    .transition(.opacity)
                }
            }
            .padding(.top, Theme.Space.s12)
        }
        .onAppear {
            if !seededInitial {
                seededInitial = true
                if initialDrawing { isDrawingOnSurface = true }
                if !initialDraftStrokes.isEmpty { drawingState.strokes = initialDraftStrokes }
            }
        }
        .onDisappear {
            removeEscMonitor()
        }
    }

    private func face(_ size: CGFloat) -> some View {
        ActorIdentityStack(actorId: avatarKey, size: size, status: projection.status, speechLevel: actor.speaking ? 0.5 : 0, provider: projection.providerSlug)
    }

    /// Nothing to look at: who it is, and what they do instead.
    private var withoutAScreen: some View {
        VStack(spacing: Theme.Space.s16) {
            face(96)
            if let doing = DesktopWall.doing(tile) {
                Text(doing).font(T.title).foregroundStyle(P.ink).multilineTextAlignment(.center).lineLimit(4).frame(maxWidth: 420)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func enterDrawingMode() {
        withAnimation(Theme.Motion.snappy) {
            talking = false
            isDrawingOnSurface = true
        }
        installEscMonitor()
    }

    private func cancelDrawingMode() {
        removeEscMonitor()
        drawingState.clear()
        withAnimation(Theme.Motion.snappy) {
            isDrawingOnSurface = false
        }
    }

    private func installEscMonitor() {
        guard !shotStatic, escMonitor == nil else { return }
        escMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            if event.keyCode == 53 { // Escape exits direct-on-surface draw mode cleanly
                DispatchQueue.main.async {
                    self.cancelDrawingMode()
                }
                return nil
            }
            return event
        }
    }

    private func removeEscMonitor() {
        if let monitor = escMonitor {
            NSEvent.removeMonitor(monitor)
            escMonitor = nil
        }
    }

    private func handleAction(_ actionID: String) {
        switch actionID {
        case "control":
            if isDrawingOnSurface { cancelDrawingMode() }
            if talking { talking = false }
            if steppedIn {
                (onHandBack ?? onStepIn)()
            } else {
                onStepIn()
            }
        case "request_control":
            tile.shared?.onRequestControl?()
        case "cancel_control_request":
            tile.shared?.onCancelControlRequest?()
        case "draw":
            if isDrawingOnSurface {
                cancelDrawingMode()
            } else {
                if steppedIn { (onHandBack ?? onStepIn)() }
                enterDrawingMode()
            }
        case "talk":
            withAnimation(Theme.Motion.snappy) {
                if talking {
                    talking = false
                } else {
                    if isDrawingOnSurface { cancelDrawingMode() }
                    if steppedIn { (onHandBack ?? onStepIn)() }
                    talking = true
                }
            }
        case "knock":
            performKnock()
        case "give_desktop":
            onGiveDesktop()
        case "clear_drawings":
            onClearAllDrawings?()
        default:
            break
        }
    }

    private func performKnock() {
        Task { @MainActor in
            _ = await onKnock?()
            withAnimation(Theme.Motion.snappy) { knockedRecently = true }
            try? await Task.sleep(for: .milliseconds(2000))
            withAnimation(Theme.Motion.snappy) { knockedRecently = false }
        }
    }

    /// Additional desktop/window controls inside the unified `...` menu.
    @ViewBuilder
    private var desktopAndWindowMenuItems: some View {
        if tile.desktop != nil {
            ForEach(windowsHere(), id: \.windowID) { window in
                Button("Take back \(window.appName)\(window.title.isEmpty || window.title == window.appName ? "" : ": \(window.title)")") { onTakeBack(window) }
            }
            Divider()
            Button("Close this desktop", role: .destructive, action: onCloseDesktop)
        } else {
            if canGiveDesktop { Button("Give \(projection.spokenName) a desktop", action: onGiveDesktop) }
            Menu("Show a window") {
                if availableWindows.isEmpty {
                    Text(screenRecordingGranted ? "No window is open" : "Allow Screen Recording in System Settings")
                }
                ForEach(availableWindows, id: \.windowID) { window in
                    let title = window.title.trimmingCharacters(in: .whitespacesAndNewlines)
                    Toggle(title.isEmpty ? window.appName : "\(window.appName): \(title)", isOn: Binding(
                        get: { attachment?.windowID == window.windowID },
                        set: { $0 ? onAttachWindow(window) : onDetachSurface() }
                    ))
                }
                Divider()
                Button("Look again", action: onRefreshWindows)
            }
        }
    }

    private func submitDrawing() {
        drawingState.finishStroke()
        let strokes = drawingState.allStrokes
        guard !sending, !strokes.isEmpty else { return }
        removeEscMonitor()
        sending = true
        flashIsError = false

        Task { @MainActor in
            let ok = await onSendDrawing(strokes)
            sending = false
            drawingState.clear()
            withAnimation(Theme.Motion.snappy) {
                isDrawingOnSurface = false
            }
            flashIsError = !ok
            flashNote = ok ? "Drawing sent" : "Pinned on screen — could not reach \(projection.spokenName)"
            try? await Task.sleep(for: .milliseconds(2000))
            flashNote = nil
            flashIsError = false
        }
    }

    private func submitTalk() {
        let trimmed = draftText.trimmingCharacters(in: .whitespacesAndNewlines)
        let imagePayload = attachedImageData
        let hasImage = (imagePayload?.isEmpty == false)
        guard !sending, (!trimmed.isEmpty || hasImage) else { return }
        sending = true
        flashIsError = false

        Task { @MainActor in
            let ok = await onTalk(trimmed, imagePayload)
            sending = false
            if ok {
                draftText = ""
                attachedImageData = nil
                attachedImagePreview = nil
                talking = false
                flashIsError = false
                flashNote = hasImage ? "Sent photo to \(projection.spokenName)" : "Sent to \(projection.spokenName)"
            } else {
                flashIsError = true
                flashNote = "Could not reach \(projection.spokenName) — try again"
            }
            try? await Task.sleep(for: .milliseconds(2000))
            flashNote = nil
            flashIsError = false
        }
    }
}
