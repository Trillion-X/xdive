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

/// Pure, unit-testable responsive toolbar rule preventing `Talk`, `Drop` and `Step in`
/// from ever clipping to `T` / `D` / `Fc` or wrapping onto a second line when a tile is narrow.
enum SurfaceTileActionLayout {
    /// Below this tile width, tile footer action buttons switch cleanly from icon+label
    /// to icon-only buttons with crisp hover tooltips and stack below the full-width actor name
    /// so names NEVER clip to `Bl...` / `C...` / `Cr...` / `N...`.
    static let compactLabelThresholdWidth: CGFloat = 380

    static func showsTextLabels(forTileWidth width: CGFloat) -> Bool {
        width >= compactLabelThresholdWidth
    }

    /// Below this tile width, identity occupies its own full-width row above compact actions
    /// so multi-actor grid cards never truncate actor names.
    static func usesStackedFooter(forTileWidth width: CGFloat) -> Bool {
        width < compactLabelThresholdWidth
    }

}

// MARK: - Direct-on-Surface Drawing State (Normalized `0...1` Coordinates Per Actor Surface)

/// One freehand stroke drawn directly over an actor's live surface preview in normalized `0...1` coordinates.
struct SurfaceDrawingStroke: Equatable, Sendable, Identifiable {
    let id: UUID
    let colorHex: String
    let lineWidth: CGFloat
    var points: [CGPoint]

    init(id: UUID = UUID(), colorHex: String, lineWidth: CGFloat = 3.0, points: [CGPoint] = []) {
        self.id = id
        self.colorHex = colorHex
        self.lineWidth = lineWidth
        self.points = points
    }

    func serialized() -> [String: Any] {
        [
            "id": id.uuidString,
            "color": colorHex,
            "width": Double(lineWidth),
            "normalized": true,
            "points": points.map { [Double(($0.x * 10000).rounded() / 10000), Double(($0.y * 10000).rounded() / 10000)] },
        ]
    }
}

/// Pure, unit-testable state machine for direct-on-surface drawing inside `ActorSurfaceTileView`.
struct SurfaceDrawingState: Equatable, Sendable {
    struct Swatch: Equatable, Sendable, Identifiable {
        let id: String
        let label: String
        let hex: String
        let srgb: UInt32
    }

    static let swatches: [Swatch] = [
        Swatch(id: "red", label: "Red ink", hex: "#FF3B30", srgb: 0xFF3B30),
        Swatch(id: "amber", label: "Amber ink", hex: "#F59E0B", srgb: 0xF59E0B),
        Swatch(id: "sky", label: "Blue ink", hex: "#0EA5E9", srgb: 0x0EA5E9),
        Swatch(id: "green", label: "Green ink", hex: "#22C55E", srgb: 0x22C55E),
    ]

    var selectedColorHex: String = swatches[0].hex
    var lineWidth: CGFloat = 3.0
    var strokes: [SurfaceDrawingStroke] = []
    var activeStroke: SurfaceDrawingStroke? = nil

    var hasStrokes: Bool {
        !strokes.isEmpty || (activeStroke?.points.isEmpty == false)
    }

    var strokeCount: Int {
        strokes.count + (activeStroke != nil ? 1 : 0)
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

    func serializedPayload() -> [[String: Any]] {
        var all = strokes
        if let active = activeStroke, !active.points.isEmpty {
            all.append(active)
        }
        return all.map { $0.serialized() }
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
        return Color(.sRGB, red: 1.0, green: 0.23, blue: 0.19)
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
    /// Every picture on a board the person arranges.
    @Published private(set) var arranging = false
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
    @Published private(set) var computers: [ComputerNow]
    /// The person's own screens can stand in this window, so all of it stays out of recordings, also while one of them fades out.
    @Published private(set) var showsOwnScreen = false
    /// Where the window the person is carrying would land.
    @Published var landing: HandOverTarget?
    /// What happened to an app that was let go there.
    @Published var handOverWords: [HandOverTarget: String] = [:]
    /// The person has the hands in the open picture.
    @Published private(set) var steppedIn = false
    private var steppedInto: String?
    @Published var lastInputStatus: String? = nil
    @Published var isVisible: Bool = false
    /// Actor IDs currently in inline surface-draw mode (disables window-background drag while drawing).
    @Published var activeDrawingActorIDs: Set<String> = []

    /// Only the screens friends share: the AIs' desktops are not in this version yet.
    var showsOnlyFriends = false
    /// You stepped back into the room: there everybody has at least a face.
    var isRoom = false

    let surfaceHub: ActorSurfaceStreamHub
    let spatialCanvasState = SpatialCanvasState()
    let inputRouter: SurfaceInputRouter

    private var topologyTask: Task<Void, Never>?
    private var inputLine: Task<Void, Never>?
    /// Pictures scrolled out of sight. They keep their last picture and cost nothing.
    private var outOfSight: Set<String> = []
    /// Which view shows a picture now. When a picture changes its row, the new view comes before the old one goes.
    private var shownBy: [String: UUID] = [:]
    /// False while the whole window is covered, minimised or on another Space.
    private var windowIsSeen = true
    /// The shelf an app is carried to is out, and shows every desktop.
    private var shelfIsOpen = false
    /// Where each picture on the wall is, from the top-left corner of the window.
    var wallPlaces: [String: CGRect] = [:]
    /// Where the window is on the screen, in Quartz points. Nil while it can't be seen.
    var windowFrame: () -> CGRect? = { nil }
    private var cancellables: Set<AnyCancellable> = []
    private weak var appState: AppState?

    /// The same cursors that stand on the screens.
    var cursors: LiveCursors? { appState?.overlay.cursors }
    var canOpenDesktops: Bool { !showsOnlyFriends && surfaceHub.desktops.canOpen }
    var screenRecordingGranted: Bool { surfaceHub.screenRecordingGranted }
    var isDrawingAnySurface: Bool { !activeDrawingActorIDs.isEmpty }
    var shouldDisableWindowBackgroundDrag: Bool { isDrawingAnySurface || arranging || steppedIn }

    init(
        appState: AppState,
        surfaceHub: ActorSurfaceStreamHub? = nil,
        inputRouter: SurfaceInputRouter? = nil
    ) {
        self.appState = appState
        let hub = surfaceHub ?? appState.actorSurfaceHub
        self.surfaceHub = hub
        self.computers = hub.computers.all
        self.inputRouter = inputRouter ?? SurfaceInputRouter(poster: CGEventPoster())
        bindHub(hub)
        bindActors(appState)
    }

    func setDrawing(_ active: Bool, for actorID: String) {
        if active {
            activeDrawingActorIDs.insert(actorID)
        } else {
            activeDrawingActorIDs.remove(actorID)
        }
    }

    private func bindHub(_ hub: ActorSurfaceStreamHub) {
        hub.$frames
            .receive(on: RunLoop.main)
            .sink { [weak self] frames in
                self?.frames = frames
            }
            .store(in: &cancellables)

        hub.$feedStates
            .receive(on: RunLoop.main)
            .sink { [weak self] states in
                self?.feedStates = states
            }
            .store(in: &cancellables)

        hub.desktops.$all
            .receive(on: RunLoop.main)
            .sink { [weak self] all in
                guard let self else { return }
                withAnimation(Theme.Motion.snappy) { self.desktops = all }
                if let open = self.openTileID, open.hasPrefix("tile:desktop:"), !all.contains(where: { "tile:\($0.id)" == open }) { self.showWall() }
                if self.isVisible { self.syncActiveStreams() }
            }
            .store(in: &cancellables)

        hub.$shared
            .receive(on: RunLoop.main)
            .sink { [weak self] screens in
                guard let self else { return }
                withAnimation(Theme.Motion.snappy) { self.shared = screens }
                if let open = self.openTileID, open.hasPrefix("tile:shared:"), self.openTile() == nil { self.showWall() }
                if self.arranging { self.spatialCanvasState.reconcile(tileIDs: self.wallTiles().map(\.id)) }
            }
            .store(in: &cancellables)

        hub.computers.$all
            .receive(on: RunLoop.main)
            .sink { [weak self] all in
                self?.computers = all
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

    private func bindActors(_ state: AppState) {
        state.$displayedActors
            .dropFirst()
            .receive(on: RunLoop.main)
            .sink { [weak self] actors in
                self?.objectWillChange.send()
                self?.surfaceHub.desktops.follow(actors)
                guard let self, self.isVisible else { return }
                self.syncActiveStreams()
                if self.arranging { self.spatialCanvasState.reconcile(tileIDs: self.wallTiles().map(\.id)) }
            }
            .store(in: &cancellables)
    }

    func activeStrip() -> ActiveActors.Strip {
        guard let state = appState else { return ActiveActors.Strip(visible: [], overflowCount: 0) }
        return ActiveActors.strip(from: state.displayedActors, connectedNames: state.connectedActorNames)
    }

    // MARK: What is on the wall

    private func owner(of desktop: AIDesktop) -> ActorSeen? {
        guard let id = desktop.ownerID, let actors = appState?.displayedActors else { return nil }
        return actors.first { $0.id == id || $0.id == desktop.shownAs } ?? actors.first { $0.name == id || ActiveActors.shortName(for: $0.name) == id }
    }

    func status(of actor: ActorSeen) -> ActorAvatarStatus { ActiveActors.status(for: actor, needsAttention: false) }

    /// The AIs this window is about. A search also finds the ones that are resting.
    private func actors() -> [ActorSeen] {
        guard !showsOnlyFriends || isRoom else { return [] }
        let strip = activeStrip()
        let all = strip.visible + (query.isEmpty ? [] : strip.idleZombies)
        return chosenActorIDs.isEmpty ? all : all.filter { chosenActorIDs.contains($0.id) }
    }

    /// Every desktop, then the window of each AI that has no desktop, then the person's own computers, then friends' screens. Not searched.
    /// The room is for people, so no computer stands there.
    private func everyTile() -> [SurfaceTile] {
        let owned = desktops.map { ($0, owner(of: $0)) }
        let withDesktop = Set(owned.compactMap(\.1?.id))
        let own = owned
            .filter { chosenActorIDs.isEmpty || $0.1.map { chosenActorIDs.contains($0.id) } == true }
            .map { SurfaceTile.fromDesktop($0.0, owner: $0.1, feedState: feedStates[$0.0.id], frame: frames[$0.0.id]) }
        let windows = showsOnlyFriends ? [] : actors()
            .filter { !withDesktop.contains($0.id) && (frames[$0.id] != nil || attachments[$0.id] != nil) }
            .map(windowTile)
        guard chosenActorIDs.isEmpty else { return own + windows }
        return own + windows + (isRoom ? [] : computers.map(SurfaceTile.fromComputer)) + shared.map(SurfaceTile.fromShared)
    }

    private func windowTile(_ actor: ActorSeen) -> SurfaceTile {
        SurfaceTile.fromLocal(actor: actor, feedState: feedStates[actor.id], frame: frames[actor.id], attachment: attachments[actor.id])
    }

    func wallTiles() -> [SurfaceTile] {
        guard !query.isEmpty else { return everyTile() }
        return everyTile().filter { DesktopWall.matches(query, DesktopWall.words(for: $0, status: status(of: $0.actor))) }
    }

    /// AIs with nothing to show: no desktop, and no window xDive can find.
    func quietActors() -> [ActorSeen] {
        let shown = Set(everyTile().map(\.actor.id))
        return actors().filter { actor in
            !shown.contains(actor.id) && DesktopWall.matches(query, [actor.name, actor.working_on ?? "", DesktopWall.asked(status(of: actor))])
        }
    }

    /// The picture that is open. An AI without one still opens, to talk to it or give it a desktop.
    func openTile() -> SurfaceTile? {
        guard let openTileID else { return nil }
        if let tile = everyTile().first(where: { $0.id == openTileID }) { return tile }
        let strip = activeStrip()
        return (strip.visible + strip.idleZombies).first { "tile:local:\($0.id)" == openTileID }.map(windowTile)
    }

    // MARK: Moving around

    func open(actors: [ActorSeen]) {
        isVisible = true
        let everybody = Set(activeStrip().visible.map(\.id))
        chosenActorIDs = !showsOnlyFriends && actors.count > 1 && Set(actors.map(\.id)) != everybody ? Set(actors.map(\.id)) : []
        if !showsOnlyFriends, actors.count == 1, let only = actors.first { focusActor(only) } else { showWall() }
        startTopologyWatchdog()
    }

    /// Opens this AI's desktop, or its window when it has none.
    func focusActor(_ actor: ActorSeen) {
        let own = desktops.first { owner(of: $0)?.id == actor.id }
        go { $0.openTileID = own.map { "tile:\($0.id)" } ?? "tile:local:\(actor.id)" }
    }

    func focusTile(_ tile: SurfaceTile) { open(tile.id) }
    func open(_ tileID: String?) { go { $0.openTileID = tileID } }

    func focusDesktop(_ id: String) { go { $0.openTileID = "tile:\(id)" } }

    func showWall() { go { _ in } }

    func showBoard() {
        go { $0.arranging = true }
        spatialCanvasState.reconcile(tileIDs: wallTiles().map(\.id))
    }

    private func go(_ there: (SurfaceViewerController) -> Void) {
        handBack()
        withAnimation(Theme.Motion.snappy) {
            openTileID = nil
            arranging = false
            there(self)
        }
        syncActiveStreams()
    }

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
        let have = Set(desktops.compactMap { owner(of: $0)?.id })
        return actors.first { !have.contains($0.id) }
    }

    func closeDesktop(_ id: String) { surfaceHub.desktops.close(id) }

    // MARK: Handing an app over

    /// With no AI and no desktop there is nobody to hand anything to.
    var canTakeApps: Bool { canOpenDesktops && (!desktops.isEmpty || appState?.actors.isEmpty == false) }

    /// Everywhere an app can go: this computer's desktops, then the AIs that get one when it arrives.
    func takers() -> [SurfaceTile] {
        let owned = desktops.map { ($0, owner(of: $0)) }
        let withDesktop = Set(owned.compactMap(\.1?.id))
        return owned
            .filter { if case .failed = $0.0.state { return false } else { return true } }
            .map { SurfaceTile.fromDesktop($0.0, owner: $0.1, feedState: feedStates[$0.0.id], frame: frames[$0.0.id]) }
            + activeStrip().visible.filter { !withDesktop.contains($0.id) }.map(windowTile)
    }

    func avatarKey(for actor: ActorSeen) -> String {
        let strip = activeStrip()
        return PopoverView.distinctAvatarKeys(for: strip.visible + strip.idleZombies)[actor.id] ?? actor.id
    }

    /// The picture in the window at this spot of the screen.
    func wallTarget(at point: CGPoint) -> HandOverTarget? {
        guard isVisible, windowIsSeen, let window = windowFrame(), window.contains(point) else { return nil }
        if let open = openTile() { return open.shared != nil || open.computer != nil ? nil : HandOverTarget(open) }
        let spot = CGPoint(x: point.x - window.minX, y: point.y - window.minY)
        guard !arranging, spot.y > SurfaceViewerChrome.headerHeight else { return nil }
        return wallTiles().first { $0.shared == nil && $0.computer == nil && wallPlaces[$0.id]?.contains(spot) == true }.map(HandOverTarget.init)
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

    /// Told by the wall as pictures scroll in and out of sight.
    func setSeen(_ seen: Bool, _ tile: SurfaceTile, by view: UUID? = nil) {
        if seen { shownBy[tile.id] = view } else {
            guard view == nil || shownBy[tile.id] == view else { return }
            shownBy[tile.id] = nil
            wallPlaces[tile.id] = nil
        }
        let changed = seen ? outOfSight.remove(tile.id) != nil : outOfSight.insert(tile.id).inserted
        if changed, openTileID == nil, isVisible { syncActiveStreams() }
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
                default: lastInputStatus = "Not sent: this screen can't take that"
                }
            }
            return nil
        }
    }

    func stop() {
        handBack()
        isVisible = false
        activeDrawingActorIDs.removeAll()
        topologyTask?.cancel()
        topologyTask = nil
        surfaceHub.stopAll()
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

    /// Asks the person's own computers by the same rules as the desktops: only what somebody looks at.
    private func lookAtComputers() {
        let shown = openTileID == nil ? everyTile() : openTile().map { [$0] } ?? []
        let owns = !isRoom && computers.contains { $0.entry.screen == true }
        if showsOwnScreen != owns { showsOwnScreen = owns }
        let seen = shown.filter { arranging || !outOfSight.contains($0.id) }.compactMap(\.computer?.id)
        let now: OwnComputers.Look = openTileID == nil ? .wall(seen: Set(seen)) : shown.first?.computer.map { OwnComputers.Look.open($0.id) } ?? .nobody
        surfaceHub.computers.look(isVisible && windowIsSeen ? now : .nobody)
    }

    private func syncActiveStreams() {
        lookAtComputers()
        if shelfIsOpen {
            surfaceHub.setActiveTargets([], desktops: desktops.map(\.id), maxEdgePx: PictureCare.wall.edge, targetFPS: PictureCare.wall.fps)
            return
        }
        guard isVisible, windowIsSeen else {
            surfaceHub.stopAll()
            return
        }
        if openTileID != nil {
            let tile = openTile()
            surfaceHub.setActiveTargets(
                tile.map { $0.desktop == nil && $0.shared == nil && $0.computer == nil ? [$0.actor] : [] } ?? [],
                desktops: tile?.desktop.map { [$0.id] } ?? [],
                maxEdgePx: PictureCare.open.edge, targetFPS: PictureCare.open.fps
            )
            return
        }
        // An AI without a desktop is always asked for, so its window shows up when it opens one.
        let withDesktop = Set(desktops.compactMap { owner(of: $0)?.id })
        surfaceHub.setActiveTargets(
            showsOnlyFriends ? [] : actors().filter { !withDesktop.contains($0.id) && (arranging || !outOfSight.contains("tile:local:\($0.id)")) },
            desktops: desktops.map(\.id).filter { arranging || !outOfSight.contains("tile:\($0)") },
            maxEdgePx: PictureCare.wall.edge, targetFPS: PictureCare.wall.fps
        )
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

/// Floating `NSPanel` that displays live actor surfaces alongside Jibran's active Dia tab or T3 Code
/// without stealing application focus (`nonactivatingPanel` + `becomesKeyOnlyIfNeeded = true`).
/// Clicking into a Talk or Drop text field still receives keyboard input seamlessly.
final class SurfaceViewerPanel: NSPanel {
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
        isMovableByWindowBackground = true
        level = .floating
        isFloatingPanel = true
        hidesOnDeactivate = false
        becomesKeyOnlyIfNeeded = true
        isReleasedWhenClosed = false
        collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        sharingType = .readOnly
    }
}

@MainActor
final class SurfaceViewerWindowController: NSObject, NSWindowDelegate {
    private let state: AppState
    let controller: SurfaceViewerController
    private(set) var window: NSWindow?
    private var drawingCancellable: AnyCancellable?
    private var recordingCancellable: AnyCancellable?

    init(state: AppState, surfaceHub: ActorSurfaceStreamHub? = nil) {
        self.state = state
        self.controller = SurfaceViewerController(appState: state, surfaceHub: surfaceHub)
        super.init()
        controller.showsOnlyFriends = !AIDesktops.areOn
        self.drawingCancellable = Publishers.CombineLatest3(
            controller.$activeDrawingActorIDs,
            controller.$arranging,
            controller.$steppedIn
        )
        .receive(on: RunLoop.main)
        .sink { [weak self] drawing, arranging, steppedIn in
            self?.window?.isMovableByWindowBackground = drawing.isEmpty && !arranging && !steppedIn
        }
        // At once, so no recording gets even one picture of it.
        self.recordingCancellable = controller.$showsOwnScreen.sink { [weak self] shows in self?.keepOutOfRecordings(shows) }
        controller.windowFrame = { [weak self] in
            guard let window = self?.window, window.isVisible else { return nil }
            return CGRect(origin: Displays.toAppKit(CGPoint(x: window.frame.minX, y: window.frame.maxY)), size: window.frame.size)
        }
    }

    private func keepOutOfRecordings(_ out: Bool) {
        window?.sharingType = out ? NSWindow.SharingType.none : NSWindow.SharingType.readOnly
    }

    func show(actors: [ActorSeen]) {
        controller.open(actors: actors)

        if let existing = window {
            existing.appearance = state.appearanceMode.nsAppearance
            existing.isMovableByWindowBackground = !controller.shouldDisableWindowBackgroundDrag
            existing.orderFront(nil)
            return
        }

        let root = SurfaceViewerView(
            state: state,
            controller: controller,
            onClose: { [weak self] in self?.close() }
        )
        let host = NSHostingController(rootView: ScreenOpener.open("screen:xdive/surface-viewer") { root })
        // Collapse macOS's default top titlebar safe-area inset so the single 36pt unified
        // toolbar sits flush with the traffic lights (zero double top bar).
        host.safeAreaRegions = []
        let panel = SurfaceViewerPanel(contentViewController: host)
        panel.appearance = state.appearanceMode.nsAppearance
        panel.minSize = NSSize(width: 480, height: 340)
        panel.setContentSize(NSSize(width: 1080, height: 680))
        panel.center()
        panel.setFrameAutosaveName("xdive-desktops")
        panel.delegate = self
        panel.setAccessibilityLabel(controller.showsOnlyFriends ? controller.computers.isEmpty ? "Your friends' screens" : "Every computer" : "Every AI's desktop")
        window = panel
        keepOutOfRecordings(controller.showsOwnScreen)
        panel.orderFront(nil)
    }

    func close() {
        controller.stop()
        window?.orderOut(nil)
    }

    var appearance: NSAppearance? { state.appearanceMode.nsAppearance }
    /// While you are in the room that shows these pictures: whether this window was here, what was open in it, and whom it was about.
    private var aside: (isShown: Bool, open: String?, chosen: Set<String>)?

    func stepAside() {
        aside = (window?.isVisible == true, controller.openTileID, controller.chosenActorIDs)
        window?.orderOut(nil)
        controller.setWindowSeen(true)
    }

    func comeBack() {
        guard let was = aside else { return }
        aside = nil
        guard was.isShown else { return controller.stop() }
        controller.chosenActorIDs = was.chosen
        controller.open(was.open)
        window?.orderFront(nil)
    }

    func windowDidChangeOcclusionState(_ notification: Notification) {
        guard let window, aside == nil else { return }
        controller.setWindowSeen(window.occlusionState.contains(.visible))
    }

    nonisolated func windowWillClose(_ notification: Notification) {
        Task { @MainActor [weak self] in
            self?.controller.stop()
        }
    }
}

// MARK: - What the window shows

struct SurfaceViewerView: View {
    @ObservedObject var state: AppState
    @ObservedObject var controller: SurfaceViewerController
    var onClose: () -> Void = {}

    @Environment(\.popoverShotStatic) private var shotStatic

    private var strip: ActiveActors.Strip { controller.activeStrip() }

    private var avatarKeys: [String: String] {
        PopoverView.distinctAvatarKeys(for: strip.visible + strip.idleZombies + controller.shared.map { SurfaceTile.fromShared($0).actor })
    }

    var body: some View {
        let open = controller.openTile()
        VStack(spacing: 0) {
            toolbar(open)
            if let open {
                tileView(for: open, isOpen: true)
                    .padding([.horizontal, .bottom], Theme.Space.s16)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if controller.arranging {
                ScreenOpener.open("screen:xdive/spatial-canvas") {
                    SpatialCanvasView(items: controller.wallTiles(), canvasState: controller.spatialCanvasState) { tile, _, isSelected in
                        tileView(for: tile, isSelectedInCanvas: isSelected)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                DesktopWallView(controller: controller, avatarKeys: avatarKeys, status: controller.status(of:))
            }
        }
        .background(P.surfaceBase)
        .blur(radius: controller.makingNew ? 12 : 0)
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
    private func tileView(for tile: SurfaceTile, isOpen: Bool = false, isSelectedInCanvas: Bool = false) -> some View {
        if let computer = tile.computer {
            ComputerCard(tile: tile, computer: computer, isOpen: isOpen, isSelected: isSelectedInCanvas) { controller.focusTile(tile) }
        } else {
            actorTile(tile, isOpen: isOpen, isSelectedInCanvas: isSelectedInCanvas)
        }
    }

    private func actorTile(_ tile: SurfaceTile, isOpen: Bool, isSelectedInCanvas: Bool) -> some View {
        let actor = tile.actor
        return ActorSurfaceTileView(
            actor: actor,
            tile: tile,
            avatarKey: avatarKeys[actor.id] ?? PopoverView.avatarIdentityKey(for: actor),
            connectedNames: state.connectedActorNames,
            attachment: controller.attachments[actor.id],
            availableWindows: controller.availableWindows,
            canGiveDesktop: controller.canOpenDesktops && tile.desktop == nil && tile.shared == nil,
            screenRecordingGranted: controller.screenRecordingGranted,
            isOpen: isOpen,
            steppedIn: isOpen && controller.steppedIn,
            cursors: controller.cursors,
            isSelectedInCanvas: isSelectedInCanvas,
            onTalk: { text in
                await state.steerActor(actor, text: text)
            },
            onDrop: { note, strokes, imageData in
                await state.sendQuickDrop(to: actor, text: note, strokes: strokes, imageData: imageData)
            },
            onDrawingModeChanged: { active in
                controller.setDrawing(active, for: actor.id)
            },
            onInput: { controller.input($0, at: $1, $2, on: tile) },
            onStepIn: { controller.steppedIn ? controller.handBack() : controller.stepIn() },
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
            },
            onFocus: { controller.focusTile(tile) }
        )
    }

    private func toolbar(_ open: SurfaceTile?) -> some View {
        HStack(spacing: Theme.Space.s8) {
            Spacer().frame(width: SurfaceViewerChrome.trafficLightLeadingClearance)
            if open != nil {
                ScreenLookTactileButton(symbol: "chevron.left", variant: .subtle, tooltip: "Back", accessibilityLabelText: "Back to every screen") {
                    controller.showWall()
                }
                .keyboardShortcut(controller.steppedIn ? nil : KeyboardShortcut.cancelAction)
                if let trouble = controller.lastInputStatus {
                    Text(trouble).font(T.callout).foregroundStyle(P.hold).lineLimit(1)
                }
                Spacer(minLength: Theme.Space.s8)
            } else {
                ScreenLookSearchField(prompt: "Search", text: $controller.query, isStatic: shotStatic, height: ScreenLookControlMetrics.height)
                    .frame(maxWidth: 260)
                Spacer(minLength: Theme.Space.s8)
                if !controller.chosenActorIDs.isEmpty {
                    ScreenLookTactileButton(title: "Show everyone", variant: .subtle) {
                        controller.chosenActorIDs = []
                        controller.showWall()
                    }
                }
                ScreenLookTactileButton(symbol: "square.on.square.dashed", variant: .subtle, isActive: controller.arranging, tooltip: "Arrange them yourself") {
                    controller.arranging ? controller.showWall() : controller.showBoard()
                }
                if controller.canOpenDesktops {
                    ScreenLookTactileButton(title: "New", symbol: "plus") { controller.makingNew = true }
                        .keyboardShortcut("n")
                }
            }
        }
        .padding(.trailing, Theme.Space.s12)
        .frame(height: SurfaceViewerChrome.headerHeight)
    }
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

private struct SurfaceDrawInputOverlay: NSViewRepresentable {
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

// MARK: - One picture, open: talk to the AI, draw on its screen, drop something, or step in

struct ActorSurfaceTileView: View {
    let actor: ActorSeen
    let tile: SurfaceTile
    let avatarKey: String
    let connectedNames: Set<String>
    let attachment: ActorSurfaceAttachment?
    let availableWindows: [ActorSurfaceWindowCandidate]
    let canGiveDesktop: Bool
    let screenRecordingGranted: Bool
    /// Open in the window, rather than one of many on the board.
    let isOpen: Bool
    /// The person has the hands here.
    let steppedIn: Bool
    let cursors: LiveCursors?
    var isSelectedInCanvas: Bool = false
    let onTalk: (String) async -> Bool
    let onDrop: (String, [[String: Any]], Data?) async -> Bool
    var onDrawingModeChanged: (Bool) -> Void = { _ in }
    let onInput: (SurfaceInputEventKind, CGPoint?, StepInNSView.More) -> Void
    let onStepIn: () -> Void
    let onGiveDesktop: () -> Void
    let onCloseDesktop: () -> Void
    let windowsHere: () -> [PlacedWindow]
    let onTakeBack: (PlacedWindow) -> Void
    let onAttachWindow: (ActorSurfaceWindowCandidate) -> Void
    let onDetachSurface: () -> Void
    let onRefreshWindows: () -> Void
    let onFocus: () -> Void

    @ViewState private var activeComposer: String = "" // "" | "talk" | "drop"
    @ViewState private var draftText: String = ""
    @ViewState private var attachedImageData: Data? = nil
    @ViewState private var attachedImagePreview: NSImage? = nil
    @ViewState private var sending: Bool = false
    @ViewState private var flashNote: String? = nil
    @ViewState private var flashIsError: Bool = false
    @ViewState private var isDrawingOnSurface: Bool = false
    @ViewState private var drawingState = SurfaceDrawingState()
    @ViewState private var escMonitor: Any? = nil
    @ViewState private var tileWidth: CGFloat = 0
    @Environment(\.popoverShotStatic) private var shotStatic

    private var effectiveTileWidth: CGFloat {
        tileWidth > 1 ? tileWidth : (isOpen ? 580 : 340)
    }

    private var showsActionLabels: Bool {
        SurfaceTileActionLayout.showsTextLabels(forTileWidth: effectiveTileWidth)
    }

    private var canSubmitComposer: Bool {
        if sending { return false }
        let hasText = !draftText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        if activeComposer == "drop" {
            return hasText || drawingState.hasStrokes || (attachedImageData?.isEmpty == false)
        }
        return hasText
    }

    private var projection: ActorHoverGlanceProjection {
        ActorHoverGlanceProjection.make(
            for: actor,
            connectedNames: connectedNames,
            windowTitle: tile.title,
            hasLiveThumbnail: tile.frameImage != nil || tile.shared != nil,
            hasVirtualDisplay: tile.desktop != nil
        )
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ZStack {
                DesktopPicture(tile: tile, cursors: cursors)
                    .allowsHitTesting(isOpen && !isDrawingOnSurface)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)

                // Rendered freehand strokes directly over this actor's live surface preview
                if drawingState.hasStrokes {
                    surfaceStrokesCanvas
                        .allowsHitTesting(false)
                }

                // Active direct-on-surface input capture (only for this actor's preview, never user's main desktop)
                if isDrawingOnSurface && !shotStatic {
                    SurfaceDrawInputOverlay(
                        onBegin: { pt in drawingState.beginStroke(at: pt) },
                        onDrag: { pt in drawingState.appendPoint(pt) },
                        onEnd: { drawingState.finishStroke() },
                        onEscape: { exitDrawingMode() }
                    )
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if steppedIn && !shotStatic {
                    StepInOverlay(send: onInput).frame(maxWidth: .infinity, maxHeight: .infinity)
                }

                // Open and only looking: one more click and the person is in.
                if isOpen, !steppedIn, !isDrawingOnSurface, tile.supportsInputRouting, !shotStatic {
                    Color.clear.contentShape(Rectangle()).onTapGesture(perform: onStepIn)
                }

                if isDrawingOnSurface {
                    surfaceDrawingControlsBar
                        .padding(8)
                        .frame(maxHeight: .infinity, alignment: .bottom)
                        .transition(.opacity.combined(with: .move(edge: .bottom)))
                }
            }
            .overlay {
                if isDrawingOnSurface || steppedIn {
                    DesktopPicture.shape
                        .strokeBorder(P.canopy, lineWidth: 2)
                        .allowsHitTesting(false)
                }
            }
            .clipShape(DesktopPicture.shape)
            // The size of the picture itself, so a drawing and a click land where they were made.
            .aspectRatio(tile.bounds.streamW / tile.bounds.streamH, contentMode: .fit)
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            VStack(alignment: .leading, spacing: 6) {
                if SurfaceTileActionLayout.usesStackedFooter(forTileWidth: effectiveTileWidth) {
                    // Narrow grid tile: give actor name full row width so names NEVER clip to `Bl...` / `C...` / `N...`
                    HStack(spacing: 7) {
                        ActorIdentityStack(
                            actorId: avatarKey,
                            size: 20,
                            status: projection.status,
                            speechLevel: actor.speaking ? 0.5 : 0,
                            provider: projection.providerSlug
                        )
                        Text(tile.desktop?.name ?? projection.spokenName)
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(P.ink)
                            .lineLimit(1)
                            .minimumScaleFactor(0.85)
                            .layoutPriority(2)
                        Spacer(minLength: 4)
                    }
                    HStack(spacing: 4) {
                        if let subtitle = quietTileSubtitle {
                            Text(subtitle)
                                .font(.system(size: 10))
                                .foregroundStyle(P.ink3)
                                .lineLimit(1)
                                .truncationMode(.tail)
                                .layoutPriority(0)
                        }
                        Spacer(minLength: 4)
                        tileActionControlsRow
                            .fixedSize(horizontal: true, vertical: false)
                            .layoutPriority(1)
                    }
                } else {
                    // Wide tile / single PiP: sleek single footer row with high-priority actor name
                    HStack(spacing: 8) {
                        ActorIdentityStack(
                            actorId: avatarKey,
                            size: 24,
                            status: projection.status,
                            speechLevel: actor.speaking ? 0.5 : 0,
                            provider: projection.providerSlug
                        )
                        VStack(alignment: .leading, spacing: 1) {
                            Text(tile.desktop?.name ?? projection.spokenName)
                                .font(.system(size: 12.5, weight: .semibold))
                                .foregroundStyle(P.ink)
                                .lineLimit(1)
                                .minimumScaleFactor(0.85)
                            if let subtitle = quietTileSubtitle {
                                Text(subtitle)
                                    .font(.system(size: 10.5))
                                    .foregroundStyle(P.ink3)
                                    .lineLimit(1)
                                    .truncationMode(.tail)
                            }
                        }
                        .layoutPriority(2)

                        Spacer(minLength: 4)

                        tileActionControlsRow
                            .fixedSize(horizontal: true, vertical: false)
                            .layoutPriority(1)
                    }
                }

                if !activeComposer.isEmpty {
                    HStack(spacing: 6) {
                        TextField(
                            activeComposer == "drop" ? "Drop note for \(projection.spokenName)…" : "Talk to \(projection.spokenName)…",
                            text: $draftText
                        )
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 12))
                        .onSubmit { submitComposer() }
                        .disabled(sending)

                        if activeComposer == "drop" {
                            ScreenLookTactileButton(
                                symbol: "photo",
                                variant: .subtle,
                                isActive: attachedImageData != nil,
                                tooltip: "Attach photo or screenshot to drop",
                                accessibilityLabelText: "Attach image"
                            ) {
                                pickDropImage()
                            }

                            ScreenLookTactileButton(
                                symbol: "doc.on.clipboard",
                                variant: .subtle,
                                tooltip: "Paste image from clipboard",
                                accessibilityLabelText: "Paste image"
                            ) {
                                pasteDropImageFromClipboard()
                            }

                            ScreenLookTactileButton(
                                title: drawButtonLabel,
                                symbol: isDrawingOnSurface ? "checkmark" : "pencil.tip",
                                variant: .subtle,
                                isActive: isDrawingOnSurface,
                                tooltip: isDrawingOnSurface
                                    ? "Finish drawing on \(projection.spokenName)'s screen (Esc)"
                                    : "Draw directly on \(projection.spokenName)'s screen"
                            ) {
                                toggleDrawingMode()
                            }
                        }

                        ScreenLookTactileButton(
                            title: sending ? "…" : (activeComposer == "drop" ? "Drop" : "Send"),
                            variant: .primary
                        ) {
                            submitComposer()
                        }
                        .disabledWhen(!canSubmitComposer)
                    }
                    .transition(.opacity.combined(with: .move(edge: .top)))
                }

                if activeComposer == "drop", let preview = attachedImagePreview {
                    HStack(spacing: 6) {
                        Image(nsImage: preview)
                            .resizable()
                            .scaledToFill()
                            .frame(width: 28, height: 28)
                            .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
                        Text("Image attached")
                            .font(.system(size: 11, weight: .medium))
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
                    .padding(.horizontal, 6)
                    .padding(.vertical, 3)
                    .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(P.glassHover))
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
        .padding(isOpen ? 0 : Theme.Space.s8)
        .overlay {
            if isSelectedInCanvas { DesktopPicture.shape.strokeBorder(P.sky, lineWidth: 1.25) }
        }
        .onGeometryChange(for: CGFloat.self, of: { $0.size.width }) { width in
            if width > 1 { tileWidth = width }
        }
        .onDisappear {
            exitDrawingMode()
        }
    }

    private var drawButtonLabel: String {
        if isDrawingOnSurface { return "Done" }
        let count = drawingState.strokeCount
        return count > 0 ? "Draw (\(count))" : "Draw"
    }

    private var surfaceStrokesCanvas: some View {
        Canvas { context, size in
            guard size.width > 1, size.height > 1 else { return }
            var all = drawingState.strokes
            if let active = drawingState.activeStroke {
                all.append(active)
            }
            for stroke in all {
                guard !stroke.points.isEmpty else { continue }
                let color = SurfaceDrawingState.color(forHex: stroke.colorHex)
                if stroke.points.count == 1, let only = stroke.points.first {
                    let pt = CGPoint(x: only.x * size.width, y: only.y * size.height)
                    let r = stroke.lineWidth * 0.75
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
                    style: StrokeStyle(lineWidth: stroke.lineWidth, lineCap: .round, lineJoin: .round)
                )
            }
        }
    }

    private var surfaceDrawingControlsBar: some View {
        HStack(spacing: 6) {
            HStack(spacing: 5) {
                ForEach(SurfaceDrawingState.swatches) { swatch in
                    let selected = drawingState.selectedColorHex.caseInsensitiveCompare(swatch.hex) == .orderedSame
                    Button {
                        drawingState.selectedColorHex = swatch.hex
                    } label: {
                        Circle()
                            .fill(SurfaceDrawingState.color(forHex: swatch.hex))
                            .frame(width: 12, height: 12)
                            .overlay(
                                Circle()
                                    .strokeBorder(Color.white.opacity(selected ? 0.95 : 0.2), lineWidth: selected ? 1.8 : 0.5)
                            )
                            .frame(width: 18, height: 18)
                    }
                    .buttonStyle(.plain)
                    .xdiveTooltip(swatch.label)
                    .accessibilityLabel(swatch.label)
                }
            }

            Divider().frame(height: 12)

            ScreenLookTactileButton(
                symbol: "arrow.uturn.backward",
                variant: .subtle,
                tooltip: "Undo last stroke",
                accessibilityLabelText: "Undo stroke"
            ) {
                drawingState.undo()
            }
            .disabled(!drawingState.hasStrokes)

            ScreenLookTactileButton(
                symbol: "trash",
                variant: .destructive,
                tooltip: "Clear strokes",
                accessibilityLabelText: "Clear strokes"
            ) {
                drawingState.clear()
            }
            .disabledWhen(!drawingState.hasStrokes)

            ScreenLookTactileButton(
                title: "Done",
                variant: .primary,
                tooltip: "Finish drawing (Esc)",
                tooltipShortcut: "Esc",
                accessibilityLabelText: "Finish drawing"
            ) {
                exitDrawingMode()
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(.ultraThinMaterial, in: Capsule())
        .overlay(Capsule().strokeBorder(P.glassBorder, lineWidth: 0.6))
    }

    private func toggleDrawingMode() {
        if isDrawingOnSurface {
            exitDrawingMode()
        } else {
            enterDrawingMode()
        }
    }

    private func enterDrawingMode() {
        withAnimation(Theme.Motion.snappy) {
            isDrawingOnSurface = true
        }
        onDrawingModeChanged(true)
        installEscMonitor()
    }

    private func exitDrawingMode() {
        removeEscMonitor()
        guard isDrawingOnSurface else { return }
        drawingState.finishStroke()
        withAnimation(Theme.Motion.snappy) {
            isDrawingOnSurface = false
        }
        onDrawingModeChanged(false)
    }

    private func installEscMonitor() {
        guard !shotStatic, escMonitor == nil else { return }
        escMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            if event.keyCode == 53 { // Escape exits direct-on-surface draw mode cleanly
                DispatchQueue.main.async {
                    self.exitDrawingMode()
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

    private var quietTileSubtitle: String? { DesktopWall.doing(tile) }

    private var tileActionControlsRow: some View {
        HStack(spacing: 4) {
            // A friend is spoken to in the room, not here.
            if tile.shared == nil {
                pictureMenu

                tileActionButton(
                    icon: "bubble.left",
                    label: "Talk",
                    active: activeComposer == "talk",
                    showsLabel: showsActionLabels,
                    tooltip: "Send a message to \(projection.spokenName)"
                ) {
                    withAnimation(Theme.Motion.snappy) {
                        if activeComposer == "talk" {
                            activeComposer = ""
                        } else {
                            exitDrawingMode()
                            activeComposer = "talk"
                        }
                    }
                }

                tileActionButton(
                    icon: "scribble.variable",
                    label: "Drop",
                    active: activeComposer == "drop",
                    showsLabel: showsActionLabels,
                    tooltip: "Drop a note or draw on \(projection.spokenName)'s screen"
                ) {
                    withAnimation(Theme.Motion.snappy) {
                        if activeComposer == "drop" {
                            exitDrawingMode()
                            activeComposer = ""
                        } else {
                            activeComposer = "drop"
                        }
                    }
                }
            }

            if !isOpen {
                tileActionButton(
                    icon: "arrow.up.left.and.arrow.down.right", label: "Open", active: false, showsLabel: showsActionLabels,
                    tooltip: "Open \(projection.spokenName)", action: onFocus
                )
            } else if tile.supportsInputRouting {
                ScreenLookTactileButton(
                    title: steppedIn ? "Hand back" : "Step in",
                    symbol: steppedIn ? "arrow.uturn.backward" : "cursorarrow",
                    variant: steppedIn ? .primary : .secondary,
                    action: onStepIn
                )
            } else if canGiveDesktop {
                ScreenLookTactileButton(title: "Give \(projection.spokenName) a desktop", symbol: "plus", variant: .primary, action: onGiveDesktop)
            }
        }
    }

    /// What this picture shows, and the way out of it.
    private var pictureMenu: some View {
        Menu {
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
        .accessibilityLabel("More for \(tile.title)")
    }

    private func tileActionButton(
        icon: String,
        label: String,
        active: Bool,
        showsLabel: Bool,
        tooltip: String,
        action: @escaping () -> Void
    ) -> some View {
        ScreenLookTactileButton(
            title: showsLabel ? label : nil,
            symbol: icon,
            variant: .subtle,
            isActive: active,
            tooltip: tooltip,
            accessibilityLabelText: "\(label) \(projection.spokenName)",
            action: action
        )
    }

    private func pickDropImage() {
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

    private func pasteDropImageFromClipboard() {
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

    private func submitComposer() {
        let trimmed = draftText.trimmingCharacters(in: .whitespacesAndNewlines)
        let mode = activeComposer
        let strokesPayload = (mode == "drop") ? drawingState.serializedPayload() : []
        let imagePayload = (mode == "drop") ? attachedImageData : nil
        let hasText = !trimmed.isEmpty
        let hasStrokes = !strokesPayload.isEmpty
        let hasImage = (imagePayload?.isEmpty == false)
        guard !sending, (hasText || (mode == "drop" && (hasStrokes || hasImage))) else { return }

        if isDrawingOnSurface {
            exitDrawingMode()
        }
        sending = true
        flashIsError = false

        Task { @MainActor in
            let ok = mode == "drop"
                ? await onDrop(trimmed, strokesPayload, imagePayload)
                : await onTalk(trimmed)
            sending = false
            if ok {
                draftText = ""
                if mode == "drop" {
                    drawingState.clear()
                    attachedImageData = nil
                    attachedImagePreview = nil
                }
                activeComposer = ""
                flashIsError = false
                if mode == "drop" {
                    if hasImage && hasText {
                        flashNote = "Dropped photo & note to \(projection.spokenName)"
                    } else if hasImage {
                        flashNote = "Dropped photo to \(projection.spokenName)"
                    } else if hasText && hasStrokes {
                        flashNote = "Dropped note & sketch to \(projection.spokenName)"
                    } else if hasStrokes {
                        flashNote = "Dropped sketch to \(projection.spokenName)"
                    } else {
                        flashNote = "Dropped to \(projection.spokenName)"
                    }
                } else {
                    flashNote = "Sent to \(projection.spokenName)"
                }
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
