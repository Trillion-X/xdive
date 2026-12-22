import AppKit
import Combine
import CoreGraphics
import SwiftUI
import XdiveClient
import XdiveCore

// MARK: - Surface Viewer Chrome & Responsive Action Layout Constants

/// Pure, unit-testable chrome geometry constants for the unified Surface Viewer window.
enum SurfaceViewerChrome {
    /// Single tight unified titlebar/toolbar height (34-38pt target; zero double titlebar).
    static let headerHeight: CGFloat = 36
    /// Leading clearance for macOS window traffic lights inside the unified 36pt bar.
    static let trafficLightLeadingClearance: CGFloat = 68
}

/// Pure, unit-testable responsive toolbar rule preventing `Talk`, `Drop`, `Focus`, `Grid`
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

    /// Concise 1-word `Screen Look` status text (never verbose `"Standing by"` that clips to `"Standing..."`).
    static func conciseStatusLabel(for status: ActorAvatarStatus) -> String {
        switch status {
        case .speaking: return "Speaking"
        case .needsYou: return "Waiting"
        case .working: return "Active"
        case .idle: return "Ready"
        }
    }

    /// Short attach trigger label guaranteed never to clip to `"Attach..."`.
    static let attachDisplayLabel: String = "Attach"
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

// MARK: - Adaptive `1 / K / All` Surface Viewer Layout Math

/// Pure, unit-testable adaptive grid calculator for `1 / K / All` live actor surfaces.
/// Maps `1` -> sleek 1×1 PiP, `2` -> `2×1`, `3...4` -> `2×2`, `5...6` -> `3×2`, `7+` -> `3×N` scrollable.
struct SurfaceViewerGridSpec: Equatable, Sendable {
    let columns: Int
    let rows: Int
    let idealWindowSize: CGSize
    let minWindowSize: CGSize
    let captureMaxEdgePx: Int
    let targetFPS: Int
    let isSinglePiP: Bool
}

enum SurfaceViewerLayout {
    static func spec(forCount count: Int) -> SurfaceViewerGridSpec {
        switch count {
        case ...1:
            return SurfaceViewerGridSpec(
                columns: 1,
                rows: 1,
                idealWindowSize: CGSize(width: 640, height: 430),
                minWindowSize: CGSize(width: 420, height: 300),
                captureMaxEdgePx: 1280,
                targetFPS: 30,
                isSinglePiP: true
            )
        case 2:
            return SurfaceViewerGridSpec(
                columns: 2,
                rows: 1,
                idealWindowSize: CGSize(width: 860, height: 420),
                minWindowSize: CGSize(width: 560, height: 300),
                captureMaxEdgePx: 720,
                targetFPS: 12,
                isSinglePiP: false
            )
        case 3, 4:
            return SurfaceViewerGridSpec(
                columns: 2,
                rows: 2,
                idealWindowSize: CGSize(width: 860, height: 590),
                minWindowSize: CGSize(width: 580, height: 420),
                captureMaxEdgePx: 640,
                targetFPS: 8,
                isSinglePiP: false
            )
        case 5, 6:
            return SurfaceViewerGridSpec(
                columns: 3,
                rows: 2,
                idealWindowSize: CGSize(width: 1080, height: 590),
                minWindowSize: CGSize(width: 720, height: 420),
                captureMaxEdgePx: 520,
                targetFPS: 6,
                isSinglePiP: false
            )
        default:
            let rows = max(2, Int(ceil(Double(count) / 3.0)))
            return SurfaceViewerGridSpec(
                columns: 3,
                rows: rows,
                idealWindowSize: CGSize(width: 1080, height: 640),
                minWindowSize: CGSize(width: 720, height: 440),
                captureMaxEdgePx: 480,
                targetFPS: 4,
                isSinglePiP: false
            )
        }
    }
}

// MARK: - Demand-Tiered Live Surface Viewer Controller (`0 Hz` when closed; real Phase S2/S3 `SCStream`, Spatial Canvas, Remote WebRTC, Focus-Safe Input Routing)

@MainActor
final class SurfaceViewerController: ObservableObject {
    /// Open string mode (`"all"` | `"subset"` | `"single"` | `"spatial_canvas"` — zero closed enums).
    @Published var viewMode: String = "all"
    @Published var selectedActorIDs: [String] = []
    @Published var focusedActorID: String? = nil
    @Published var focusedTileID: String? = nil
    @Published var showIdleZombies: Bool = false
    @Published var snapshots: [String: ActorGlanceSnapshot] = [:]
    @Published var frames: [String: ActorSurfaceFrame] = [:]
    @Published var feedStates: [String: ActorSurfaceFeedState] = [:]
    @Published var attachments: [String: ActorSurfaceAttachment] = [:]
    @Published var availableWindows: [ActorSurfaceWindowCandidate] = []
    @Published var remoteTiles: [SurfaceTile] = []
    @Published var interactiveRoutingEnabled: Bool = false
    @Published var lastInputStatus: String? = nil
    @Published var isVisible: Bool = false
    /// Actor IDs currently in inline surface-draw mode (disables window-background drag while drawing).
    @Published var activeDrawingActorIDs: Set<String> = []

    let surfaceHub: ActorSurfaceStreamHub
    let spatialCanvasState = SpatialCanvasState()
    let remoteBridge: RemoteWebRTCSurfaceBridge
    let inputRouter: SurfaceInputRouter
    var onInputRouted: ((SurfaceRoutedInput) -> Void)?
    var onInputRefused: ((Error) -> Void)?

    private var topologyTask: Task<Void, Never>?
    private var cancellables: Set<AnyCancellable> = []
    private weak var appState: AppState?

    var virtualDisplayAvailable: Bool { surfaceHub.virtualDisplayAvailable }
    var screenRecordingGranted: Bool { surfaceHub.screenRecordingGranted }
    var isDrawingAnySurface: Bool { !activeDrawingActorIDs.isEmpty }
    var shouldDisableWindowBackgroundDrag: Bool { isDrawingAnySurface || viewMode == "spatial_canvas" }

    init(
        appState: AppState,
        surfaceHub: ActorSurfaceStreamHub? = nil,
        remoteBridge: RemoteWebRTCSurfaceBridge? = nil,
        inputRouter: SurfaceInputRouter? = nil
    ) {
        self.appState = appState
        let hub = surfaceHub ?? appState.actorSurfaceHub
        self.surfaceHub = hub
        let bridge = remoteBridge ?? RemoteWebRTCSurfaceBridge()
        self.remoteBridge = bridge
        self.inputRouter = inputRouter ?? SurfaceInputRouter(
            dispatcher: NonActivatingSurfaceInputDispatcher(
                poster: CGEventPoster(),
                remoteHandler: { [weak bridge] routed in
                    try await bridge?.forwardInput(routed)
                }
            )
        )
        bindHub(hub)
        bindRemoteBridge(bridge)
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
                self?.snapshots = frames.mapValues { $0.asGlanceSnapshot() }
            }
            .store(in: &cancellables)

        hub.$feedStates
            .receive(on: RunLoop.main)
            .sink { [weak self] states in
                self?.feedStates = states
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

    private func bindRemoteBridge(_ bridge: RemoteWebRTCSurfaceBridge) {
        bridge.$remoteTiles
            .receive(on: RunLoop.main)
            .sink { [weak self] tiles in
                guard let self else { return }
                self.remoteTiles = tiles
                if self.viewMode == "spatial_canvas" {
                    self.spatialCanvasState.reconcile(tileIDs: self.unifiedTiles().map(\.id))
                }
            }
            .store(in: &cancellables)
    }

    private func bindActors(_ state: AppState) {
        state.$actors
            .dropFirst()
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                guard let self, self.isVisible else { return }
                self.syncActiveStreams()
                if self.viewMode == "spatial_canvas" {
                    self.spatialCanvasState.reconcile(tileIDs: self.unifiedTiles().map(\.id))
                }
            }
            .store(in: &cancellables)
    }

    func activeStrip() -> ActiveActors.Strip {
        guard let state = appState else { return ActiveActors.Strip(visible: [], overflowCount: 0) }
        return ActiveActors.strip(from: state.actors, connectedNames: state.connectedActorNames)
    }

    /// Actors currently displayed in the grid (`1`, `K`, `All`, or `Spatial`).
    func displayedActors() -> [ActorSeen] {
        let strip = activeStrip()
        let active = strip.visible
        if viewMode == "single" {
            if let focusedActorID,
               let single = (active + strip.idleZombies).first(where: { $0.id == focusedActorID }) {
                return [single]
            }
            if let focusedTileID, remoteTiles.contains(where: { $0.id == focusedTileID }) {
                return []
            }
        }
        if viewMode == "subset", !selectedActorIDs.isEmpty {
            let byID = Dictionary(uniqueKeysWithValues: (active + strip.idleZombies).map { ($0.id, $0) })
            let subset = selectedActorIDs.compactMap { byID[$0] }
            if !subset.isEmpty { return subset }
        }
        return active
    }

    /// Unified `SurfaceTile` list combining local actors and remote WebRTC peer tiles side-by-side
    /// under the exact same contract (zero human-vs-AI or local-vs-remote structural split).
    func unifiedTiles() -> [SurfaceTile] {
        let localTiles: [SurfaceTile] = displayedActors().map { actor in
            SurfaceTile.fromLocal(
                actor: actor,
                feedState: feedStates[actor.id],
                frame: frames[actor.id],
                attachment: attachments[actor.id]
            )
        }
        if viewMode == "single" {
            if let focusedTileID, let remote = remoteTiles.first(where: { $0.id == focusedTileID }) {
                return [remote]
            }
            if let firstLocal = localTiles.first {
                return [firstLocal]
            }
            return remoteTiles.first.map { [$0] } ?? []
        }
        return localTiles + remoteTiles
    }

    func open(actors: [ActorSeen]) {
        if actors.count == 1, let only = actors.first {
            focusedActorID = only.id
            focusedTileID = "tile:local:\(only.id)"
            selectedActorIDs = [only.id]
            viewMode = "single"
        } else if actors.count >= 2 {
            selectedActorIDs = actors.map(\.id)
            focusedActorID = nil
            focusedTileID = nil
            viewMode = "subset"
        } else {
            selectedActorIDs = []
            focusedActorID = nil
            focusedTileID = nil
            viewMode = "all"
        }
        isVisible = true
        syncActiveStreams()
        startTopologyWatchdog()
    }

    func focusActor(_ actor: ActorSeen) {
        focusedActorID = actor.id
        focusedTileID = "tile:local:\(actor.id)"
        viewMode = "single"
        syncActiveStreams()
    }

    func focusTile(_ tile: SurfaceTile) {
        focusedTileID = tile.id
        focusedActorID = tile.isRemoteWebRTC ? nil : tile.actor.id
        viewMode = "single"
        syncActiveStreams()
    }

    func showAll() {
        focusedActorID = nil
        focusedTileID = nil
        viewMode = "all"
        syncActiveStreams()
    }

    func showSubset() {
        guard !selectedActorIDs.isEmpty else {
            showAll()
            return
        }
        focusedActorID = nil
        focusedTileID = nil
        viewMode = selectedActorIDs.count == 1 ? "single" : "subset"
        if selectedActorIDs.count == 1, let firstID = selectedActorIDs.first {
            focusedActorID = firstID
            focusedTileID = "tile:local:\(firstID)"
        }
        syncActiveStreams()
    }

    func showSpatialCanvas() {
        focusedActorID = nil
        focusedTileID = nil
        viewMode = "spatial_canvas"
        spatialCanvasState.reconcile(tileIDs: unifiedTiles().map(\.id))
        syncActiveStreams()
    }

    func connectRemoteRoom(signalURL: URL, roomID: String, token: String) async throws {
        try await remoteBridge.connect(signalURL: signalURL, roomID: roomID, token: token)
        remoteTiles = remoteBridge.remoteTiles
        if viewMode == "spatial_canvas" {
            spatialCanvasState.reconcile(tileIDs: unifiedTiles().map(\.id))
        }
    }

    func disconnectRemoteRoom() {
        remoteBridge.disconnect()
        remoteTiles = remoteBridge.remoteTiles
    }

    /// Translates a viewer tap at `(point, viewportSize)` into normalized `(u, v)` and dispatches
    /// through `SurfaceInputRouter` with zero foreground focus stealing (`stealsFocus == false`).
    @discardableResult
    func routeInteractiveTap(
        at point: CGPoint,
        in viewportSize: CGSize,
        tile: SurfaceTile,
        localActorID: String = "actor:local",
        approval: SurfaceInputControlApproval? = nil
    ) async -> SurfaceRoutedInput? {
        let mapped = SurfaceInputCoordMath.viewerToNormalized(
            point: point,
            viewerSize: viewportSize,
            streamSize: CGSize(width: tile.bounds.streamW, height: tile.bounds.streamH),
            clamp: false
        )
        guard mapped.insideVideo else {
            let err = SurfaceInputAccessError.outsideVideoBounds
            lastInputStatus = err.description
            onInputRefused?(err)
            return nil
        }
        let ev = SurfaceInputEvent(
            actorID: localActorID,
            surfaceID: tile.surfaceID,
            kind: .click,
            u: mapped.u,
            v: mapped.v
        )
        do {
            let routed = try await inputRouter.routeAndDispatch(
                ev,
                tile: tile,
                peerACLMode: tile.aclMode,
                isOwner: !tile.isRemoteWebRTC,
                approval: approval
            )
            lastInputStatus = nil
            onInputRouted?(routed)
            return routed
        } catch {
            lastInputStatus = String(describing: error)
            onInputRefused?(error)
            return nil
        }
    }

    func stop() {
        isVisible = false
        activeDrawingActorIDs.removeAll()
        topologyTask?.cancel()
        topologyTask = nil
        surfaceHub.stopAll()
    }

    @discardableResult
    func attachVirtualDisplay(for actor: ActorSeen) -> ActorSurfaceAttachment? {
        surfaceHub.attachVirtualDisplay(for: actor)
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

    private func syncActiveStreams() {
        guard isVisible else {
            surfaceHub.stopAll()
            return
        }
        let targets = displayedActors()
        guard !targets.isEmpty else {
            surfaceHub.stopAll()
            return
        }
        let spec = SurfaceViewerLayout.spec(forCount: targets.count)
        surfaceHub.setActiveTargets(
            targets,
            tierID: "live",
            maxEdgePx: spec.captureMaxEdgePx,
            targetFPS: spec.targetFPS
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

// MARK: - Non-Activating Floating `1 / K / All` Surface Viewer Panel (Zero Focus Stealing)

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

    init(state: AppState, surfaceHub: ActorSurfaceStreamHub? = nil) {
        self.state = state
        self.controller = SurfaceViewerController(appState: state, surfaceHub: surfaceHub)
        super.init()
        self.drawingCancellable = Publishers.CombineLatest(
            controller.$activeDrawingActorIDs,
            controller.$viewMode
        )
        .receive(on: RunLoop.main)
        .sink { [weak self] activeIDs, mode in
            self?.window?.isMovableByWindowBackground = activeIDs.isEmpty && mode != "spatial_canvas"
        }
    }

    func show(actors: [ActorSeen]) {
        controller.open(actors: actors)
        let displayedCount = max(1, controller.unifiedTiles().count)
        let spec = SurfaceViewerLayout.spec(forCount: displayedCount)

        if let existing = window {
            existing.appearance = state.appearanceMode.nsAppearance
            existing.minSize = spec.minWindowSize
            existing.isMovableByWindowBackground = !controller.shouldDisableWindowBackgroundDrag
            existing.orderFront(nil)
            return
        }

        let root = SurfaceViewerView(
            state: state,
            controller: controller,
            onClose: { [weak self] in self?.close() }
        )
        let host = NSHostingController(rootView: root)
        // Collapse macOS's default top titlebar safe-area inset so the single 36pt unified
        // toolbar sits flush with the traffic lights (zero double top bar).
        host.safeAreaRegions = []
        let panel = SurfaceViewerPanel(contentViewController: host)
        panel.appearance = state.appearanceMode.nsAppearance
        panel.minSize = spec.minWindowSize
        panel.setContentSize(spec.idealWindowSize)
        panel.center()
        panel.delegate = self
        panel.setAccessibilityLabel("xdive live actor surfaces")
        window = panel
        panel.orderFront(nil)
    }

    func close() {
        controller.stop()
        window?.orderOut(nil)
    }

    nonisolated func windowWillClose(_ notification: Notification) {
        Task { @MainActor [weak self] in
            self?.controller.stop()
        }
    }
}

// MARK: - Surface Viewer SwiftUI Content

struct SurfaceViewerView: View {
    @ObservedObject var state: AppState
    @ObservedObject var controller: SurfaceViewerController
    var onClose: () -> Void = {}

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.popoverShotStatic) private var shotStatic

    private var strip: ActiveActors.Strip {
        ActiveActors.strip(from: state.actors, connectedNames: state.connectedActorNames)
    }

    private var displayed: [ActorSeen] {
        controller.displayedActors()
    }

    private var tiles: [SurfaceTile] {
        controller.unifiedTiles()
    }

    private var spec: SurfaceViewerGridSpec {
        SurfaceViewerLayout.spec(forCount: max(1, tiles.count))
    }

    private var avatarKeys: [String: String] {
        PopoverView.distinctAvatarKeys(for: strip.visible + strip.idleZombies + controller.remoteTiles.map(\.actor))
    }

    private var liveStreamCount: Int {
        tiles.filter { $0.feedState.isLiveStreaming }.count
    }

    private var remoteTileCount: Int {
        tiles.filter(\.isRemoteWebRTC).count
    }

    var body: some View {
        let isDark = colorScheme == .dark
        VStack(spacing: 0) {
            toolbarHeader

            if tiles.isEmpty {
                emptyState
            } else if controller.viewMode == "spatial_canvas" {
                SpatialCanvasView(items: tiles, canvasState: controller.spatialCanvasState) { tile, _, isSelected in
                    tileView(for: tile, fillsAvailableHeight: true, isSelectedInCanvas: isSelected)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if spec.isSinglePiP, let only = tiles.first {
                // Single-actor PiP fills available window height cleanly with ZERO forced scrollbars.
                VStack(alignment: .leading, spacing: 8) {
                    tileView(for: only, fillsAvailableHeight: true)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)

                    if !strip.idleZombies.isEmpty {
                        quietZombiesDisclosure(strip.idleZombies)
                    }
                }
                .padding(10)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if tiles.count <= 6 && !controller.showIdleZombies {
                // Adaptive 2x1, 2x2, 3x2 grid fills viewport cleanly without scrollbars.
                VStack(alignment: .leading, spacing: 8) {
                    fittedMultiGrid(tiles: tiles, columns: spec.columns, rows: spec.rows)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)

                    if !strip.idleZombies.isEmpty {
                        quietZombiesDisclosure(strip.idleZombies)
                    }
                }
                .padding(10)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView(.vertical, showsIndicators: true) {
                    VStack(alignment: .leading, spacing: 10) {
                        let gridColumns = Array(
                            repeating: GridItem(.flexible(minimum: 220), spacing: 10),
                            count: spec.columns
                        )
                        LazyVGrid(columns: gridColumns, spacing: 10) {
                            ForEach(tiles, id: \.id) { tile in
                                tileView(for: tile, fillsAvailableHeight: false)
                            }
                        }

                        if !strip.idleZombies.isEmpty {
                            quietZombiesDisclosure(strip.idleZombies)
                        }
                    }
                    .padding(10)
                }
            }
        }
        .background(isDark ? Color(white: 0.08) : Color(white: 0.965))
        .ignoresSafeArea(.container, edges: .top)
    }

    @ViewBuilder
    private func fittedMultiGrid(tiles: [SurfaceTile], columns: Int, rows: Int) -> some View {
        let safeCols = max(1, columns)
        let rowChunks: [[SurfaceTile]] = stride(from: 0, to: tiles.count, by: safeCols).map { start in
            Array(tiles[start..<min(start + safeCols, tiles.count)])
        }
        VStack(spacing: 10) {
            ForEach(Array(rowChunks.enumerated()), id: \.offset) { _, rowTiles in
                HStack(spacing: 10) {
                    ForEach(rowTiles, id: \.id) { tile in
                        tileView(for: tile, fillsAvailableHeight: true)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                    if rowTiles.count < safeCols {
                        ForEach(0..<(safeCols - rowTiles.count), id: \.self) { _ in
                            Color.clear.frame(maxWidth: .infinity, maxHeight: .infinity)
                        }
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }

    private func tileView(
        for tile: SurfaceTile,
        fillsAvailableHeight: Bool,
        isSelectedInCanvas: Bool = false
    ) -> some View {
        let actor = tile.actor
        return ActorSurfaceTileView(
            actor: actor,
            tile: tile,
            avatarKey: avatarKeys[actor.id] ?? PopoverView.avatarIdentityKey(for: actor),
            connectedNames: state.connectedActorNames,
            snapshot: tile.isRemoteWebRTC ? nil : controller.snapshots[actor.id],
            feedState: tile.isRemoteWebRTC ? tile.feedState : controller.feedStates[actor.id],
            attachment: tile.isRemoteWebRTC ? nil : controller.attachments[actor.id],
            availableWindows: controller.availableWindows,
            virtualDisplayAvailable: controller.virtualDisplayAvailable,
            screenRecordingGranted: controller.screenRecordingGranted,
            isSinglePiP: spec.isSinglePiP && controller.viewMode != "spatial_canvas",
            fillsAvailableHeight: fillsAvailableHeight,
            interactiveEnabled: controller.interactiveRoutingEnabled && tile.supportsInputRouting,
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
            onInteractiveTap: { point, viewportSize in
                Task { @MainActor in
                    await controller.routeInteractiveTap(at: point, in: viewportSize, tile: tile)
                }
            },
            onAttachVirtualDisplay: {
                _ = controller.attachVirtualDisplay(for: actor)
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
            onFocus: {
                if controller.viewMode == "single" && (strip.visible.count + controller.remoteTiles.count) > 1 {
                    controller.showAll()
                } else {
                    controller.focusTile(tile)
                }
            }
        )
    }

    private var toolbarHeader: some View {
        HStack(spacing: 8) {
            Spacer().frame(width: SurfaceViewerChrome.trafficLightLeadingClearance)

            XdiveMark(size: 15)

            Text(headerTitle)
                .font(.system(size: 12.5, weight: .semibold))
                .foregroundStyle(P.ink)
                .lineLimit(1)

            Text(surfaceCountSummary)
                .font(.system(size: 10.5, weight: .medium).monospacedDigit())
                .foregroundStyle(P.ink3)
                .fixedSize()

            Spacer(minLength: 8)

            // Focus-safe interactive input routing toggle (zero foreground focus stealing)
            Button {
                controller.interactiveRoutingEnabled.toggle()
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: controller.interactiveRoutingEnabled ? "cursorarrow.click.2" : "eye")
                        .font(.system(size: 10, weight: .semibold))
                    Text(controller.interactiveRoutingEnabled ? "Control" : "Observe")
                        .font(.system(size: 10.5, weight: .medium))
                        .fixedSize()
                }
                .foregroundStyle(controller.interactiveRoutingEnabled ? P.landed : P.ink2)
                .padding(.horizontal, 7)
                .frame(height: 22)
                .background(
                    RoundedRectangle(cornerRadius: Theme.Radius.chip, style: .continuous)
                        .fill(controller.interactiveRoutingEnabled ? P.landedSoft : P.glassWell)
                )
            }
            .buttonStyle(.plain)
            .xdiveTooltip(
                controller.interactiveRoutingEnabled
                    ? "Interactive input routing active (zero focus steal)"
                    : "Enable non-focus-stealing click/scroll input routing"
            )

            // 1 / K / All / Spatial selector pills (open string modes, zero closed enums)
            HStack(spacing: 2) {
                if let first = tiles.first {
                    viewerModeButton(
                        title: "1",
                        active: controller.viewMode == "single",
                        tooltip: "Single focused PiP surface"
                    ) {
                        controller.focusTile(first)
                    }
                }
                if controller.selectedActorIDs.count >= 2 && controller.selectedActorIDs.count < strip.visible.count {
                    viewerModeButton(
                        title: "\(controller.selectedActorIDs.count)",
                        active: controller.viewMode == "subset",
                        tooltip: "Show \(controller.selectedActorIDs.count) selected surfaces"
                    ) {
                        controller.showSubset()
                    }
                }
                viewerModeButton(
                    title: "All",
                    active: controller.viewMode == "all",
                    tooltip: "Show all active actor surfaces in an adaptive grid"
                ) {
                    controller.showAll()
                }
                viewerModeButton(
                    title: "Spatial",
                    active: controller.viewMode == "spatial_canvas",
                    tooltip: "Pan & zoom spatial canvas board"
                ) {
                    controller.showSpatialCanvas()
                }
            }
            .padding(2)
            .background(RoundedRectangle(cornerRadius: Theme.Radius.button, style: .continuous).fill(P.glassWell))
            .fixedSize()
        }
        .padding(.horizontal, 10)
        .frame(height: SurfaceViewerChrome.headerHeight)
    }

    private var surfaceCountSummary: String {
        if remoteTileCount > 0 {
            return "\(tiles.count) live · \(remoteTileCount) remote"
        }
        if liveStreamCount > 0 {
            return "\(liveStreamCount)/\(tiles.count) streaming"
        }
        return "\(tiles.count) active"
    }

    private var headerTitle: String {
        if controller.viewMode == "single", let first = tiles.first {
            return ActiveActors.shortName(for: first.actor.name)
        }
        return "Live surfaces"
    }

    private func viewerModeButton(title: String, active: Bool, tooltip: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 10.5, weight: active ? .semibold : .medium))
                .foregroundStyle(active ? P.ink : P.ink2)
                .padding(.horizontal, 8)
                .frame(height: 20)
                .background {
                    if active {
                        TactileButtonFace(primary: false, pressed: false, cornerRadius: Theme.Radius.chip)
                    }
                }
                .contentShape(RoundedRectangle(cornerRadius: Theme.Radius.chip, style: .continuous))
        }
        .buttonStyle(TactilePressStyle())
        .xdiveTooltip(tooltip, visibleTriggerLabel: title)
        .accessibilityLabel(tooltip)
    }

    private var emptyState: some View {
        VStack(spacing: 10) {
            Image(systemName: "rectangle.on.rectangle.angled")
                .font(.system(size: 26, weight: .regular))
                .foregroundStyle(P.ink3)
            Text("No active actors right now")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(P.ink)
            Text("Invite a teammate or start an AI session to see their live surfaces side-by-side here.")
                .font(T.callout)
                .foregroundStyle(P.ink3)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 320)
            if !strip.idleZombies.isEmpty {
                quietZombiesDisclosure(strip.idleZombies)
                    .padding(.top, 8)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(24)
    }

    private func quietZombiesDisclosure(_ zombies: [ActorSeen]) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Button {
                withAnimation(Theme.Motion.snappy) {
                    controller.showIdleZombies.toggle()
                }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: controller.showIdleZombies ? "chevron.down" : "chevron.right")
                        .font(.system(size: 9, weight: .semibold))
                    Text("Idle background terminals (\(zombies.count))")
                        .font(.system(size: 11, weight: .medium))
                }
                .foregroundStyle(P.ink3)
            }
            .buttonStyle(.plain)
            .xdiveTooltip("Quiet background terminals hidden from your live strip")

            if controller.showIdleZombies {
                VStack(alignment: .leading, spacing: 5) {
                    ForEach(zombies, id: \.id) { z in
                        HStack(spacing: 8) {
                            Circle().fill(P.ink3.opacity(0.4)).frame(width: 6, height: 6)
                            Text(ActiveActors.shortName(for: z.name))
                                .font(.system(size: 11.5, weight: .medium))
                                .foregroundStyle(P.ink2)
                            if let work = z.working_on, !work.isEmpty {
                                Text("· \(work)")
                                    .font(T.caption)
                                    .foregroundStyle(P.ink3)
                                    .lineLimit(1)
                            }
                            Spacer()
                            Button("View") {
                                controller.focusActor(z)
                            }
                            .buttonStyle(SecondaryButton())
                            .xdiveTooltip("Inspect \(ActiveActors.shortName(for: z.name))", visibleTriggerLabel: "View")
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(RoundedRectangle(cornerRadius: Theme.Radius.chip, style: .continuous).fill(P.glassWell))
                    }
                }
            }
        }
        .padding(.top, 2)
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

// MARK: - Single Actor Live Surface Tile (Live Isolated Frame or Honest Live Activity Card — NEVER a Black Box)

struct ActorSurfaceTileView: View {
    let actor: ActorSeen
    var tile: SurfaceTile? = nil
    let avatarKey: String
    let connectedNames: Set<String>
    let snapshot: ActorGlanceSnapshot?
    let feedState: ActorSurfaceFeedState?
    let attachment: ActorSurfaceAttachment?
    let availableWindows: [ActorSurfaceWindowCandidate]
    let virtualDisplayAvailable: Bool
    let screenRecordingGranted: Bool
    let isSinglePiP: Bool
    var fillsAvailableHeight: Bool = true
    var interactiveEnabled: Bool = false
    var isSelectedInCanvas: Bool = false
    let onTalk: (String) async -> Bool
    let onDrop: (String, [[String: Any]], Data?) async -> Bool
    var onDrawingModeChanged: (Bool) -> Void = { _ in }
    var onInteractiveTap: ((CGPoint, CGSize) -> Void)? = nil
    let onAttachVirtualDisplay: () -> Void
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
    @ViewState private var lastClickIndicator: CGPoint? = nil
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.popoverShotStatic) private var shotStatic

    private var isRemoteWebRTC: Bool {
        tile?.isRemoteWebRTC == true
    }

    private var previewImage: CGImage? {
        tile?.frameImage ?? snapshot?.image
    }

    private var effectiveTileWidth: CGFloat {
        tileWidth > 1 ? tileWidth : (isSinglePiP ? 580 : 340)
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

    private var hasVirtualDisplay: Bool {
        snapshot?.providerID == "virtual_display"
            || feedState?.providerID == "virtual_display"
            || attachment?.providerID == "virtual_display"
    }

    private var projection: ActorHoverGlanceProjection {
        ActorHoverGlanceProjection.make(
            for: actor,
            connectedNames: connectedNames,
            windowAppName: snapshot?.appName,
            windowTitle: snapshot?.windowTitle,
            hasLiveThumbnail: snapshot != nil,
            hasVirtualDisplay: hasVirtualDisplay
        )
    }

    private var statusColor: Color {
        switch projection.status {
        case .speaking: return P.canopy
        case .needsYou: return P.hold
        case .working: return P.landed
        case .idle: return P.ink3
        }
    }

    private var sourceBadgeTooltip: String {
        guard let feedState else {
            return snapshot != nil ? "Live isolated surface capture" : "Live activity projection (no attached window)"
        }
        switch feedState.status {
        case .streaming(let fps, let width, let height):
            let roundedFPS = max(1, Int(fps.rounded()))
            let source = feedState.providerID == "virtual_display" ? "Isolated off-screen virtual display" : "Isolated desktop-independent window"
            return "\(source) · \(width)×\(height) @ \(roundedFPS) fps"
        case .waitingForFirstFrame:
            return "Connected to \(feedState.attachmentLabel ?? "isolated surface"), waiting for first frame"
        case .noAttachedSurface(let reason):
            return reason
        case .dormant:
            return "Capture paused (0 Hz)"
        }
    }

    var body: some View {
        let isDark = colorScheme == .dark
        let cardShape = RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous)
        let previewShape = RoundedRectangle(
            cornerRadius: Theme.Radius.concentricInner(outer: Theme.Radius.card, inset: 4),
            style: .continuous
        )

        VStack(alignment: .leading, spacing: 0) {
            // Surface preview area: full aspect-fit frame (ZERO cropping, ZERO forced scrolling)
            // + direct-on-surface drawing overlay scoped to THIS actor's surface
            // + optional focus-safe interactive input forwarding (`SurfaceInputRouter`).
            ZStack {
                if let previewImage {
                    ZStack {
                        (isDark ? Color.black.opacity(0.48) : Color.black.opacity(0.06))
                        Image(decorative: previewImage, scale: 1.0)
                            .resizable()
                            .interpolation(.high)
                            .aspectRatio(contentMode: .fit)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                    .frame(maxWidth: .infinity, maxHeight: fillsAvailableHeight ? .infinity : nil)
                    .frame(minHeight: isSinglePiP ? 180 : 128, maxHeight: fillsAvailableHeight ? .infinity : 204)
                } else {
                    liveActivityCanvas(isDark: isDark)
                        .frame(maxWidth: .infinity, maxHeight: fillsAvailableHeight ? .infinity : nil)
                        .frame(minHeight: isSinglePiP ? 180 : 128, maxHeight: fillsAvailableHeight ? .infinity : 204)
                }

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
                } else if interactiveEnabled && !shotStatic, let onInteractiveTap {
                    GeometryReader { viewportGeo in
                        ZStack {
                            Color.clear
                                .contentShape(Rectangle())
                                .gesture(
                                    SpatialTapGesture()
                                        .onEnded { value in
                                            lastClickIndicator = value.location
                                            onInteractiveTap(value.location, viewportGeo.size)
                                        }
                                )
                            if let clickPt = lastClickIndicator {
                                Circle()
                                    .stroke(P.landed, lineWidth: 2)
                                    .frame(width: 18, height: 18)
                                    .position(clickPt)
                                    .allowsHitTesting(false)
                            }
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }

                // Top overlay bar: crisp, quiet minimal Screen Look metadata (zero off-brand capsules)
                VStack(spacing: 0) {
                    HStack(spacing: 6) {
                        let conciseStatus = SurfaceTileActionLayout.conciseStatusLabel(for: projection.status)
                        HStack(spacing: 4) {
                            Circle().fill(statusColor).frame(width: 5, height: 5)
                            Text(conciseStatus)
                                .font(.system(size: 10, weight: .medium))
                                .foregroundStyle(previewImage != nil ? Color.white.opacity(0.92) : P.ink2)
                                .fixedSize(horizontal: true, vertical: false)
                        }
                        .padding(.horizontal, previewImage != nil ? 6 : 2)
                        .frame(height: 18)
                        .background {
                            if previewImage != nil {
                                RoundedRectangle(cornerRadius: Theme.Radius.chip, style: .continuous)
                                    .fill(Color.black.opacity(0.42))
                            }
                        }

                        if isDrawingOnSurface {
                            HStack(spacing: 4) {
                                Image(systemName: "pencil.tip")
                                    .font(.system(size: 9.5, weight: .semibold))
                                    .foregroundStyle(SurfaceDrawingState.color(forHex: drawingState.selectedColorHex))
                                Text("Drawing")
                                    .font(.system(size: 10, weight: .semibold))
                                    .foregroundStyle(P.ink)
                                    .fixedSize(horizontal: true, vertical: false)
                            }
                            .padding(.horizontal, 6)
                            .frame(height: 18)
                            .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: Theme.Radius.chip, style: .continuous))
                        }

                        Spacer(minLength: 4)

                        surfaceSourceBadge
                    }
                    .padding(.horizontal, 9)
                    .padding(.top, 7)

                    Spacer(minLength: 0)

                    // Compact in-surface drawing controls bar (swatches, Undo, Clear, Done / Esc)
                    if isDrawingOnSurface {
                        surfaceDrawingControlsBar
                            .padding(.horizontal, 8)
                            .padding(.bottom, 8)
                            .transition(.opacity.combined(with: .move(edge: .bottom)))
                    }
                }
            }
            .overlay {
                if isDrawingOnSurface {
                    previewShape
                        .strokeBorder(P.canopy.opacity(0.8), lineWidth: 1.5)
                        .allowsHitTesting(false)
                }
            }
            .clipShape(previewShape)
            .padding(6)
            .frame(maxWidth: .infinity, maxHeight: fillsAvailableHeight ? .infinity : nil)

            // Footer: full-width non-truncating actor identity + responsive Talk / Drop / Focus controls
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
                        Text(projection.spokenName)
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
                            Text(projection.spokenName)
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
                            Button {
                                pickDropImage()
                            } label: {
                                Image(systemName: "photo")
                                    .font(.system(size: 11, weight: .medium))
                                    .foregroundStyle(attachedImageData != nil ? P.canopy : P.ink2)
                                    .frame(width: 24, height: 24)
                                    .buttonFace(primary: false, pressed: attachedImageData != nil, cornerRadius: Theme.Radius.chip)
                            }
                            .buttonStyle(TactilePressStyle())
                            .xdiveTooltip("Attach photo or screenshot to drop")
                            .accessibilityLabel("Attach image")

                            Button {
                                pasteDropImageFromClipboard()
                            } label: {
                                Image(systemName: "doc.on.clipboard")
                                    .font(.system(size: 10.5, weight: .medium))
                                    .foregroundStyle(P.ink2)
                                    .frame(width: 24, height: 24)
                                    .buttonFace(primary: false, pressed: false, cornerRadius: Theme.Radius.chip)
                            }
                            .buttonStyle(TactilePressStyle())
                            .xdiveTooltip("Paste image from clipboard")
                            .accessibilityLabel("Paste image")

                            Button {
                                toggleDrawingMode()
                            } label: {
                                HStack(spacing: 4) {
                                    Image(systemName: isDrawingOnSurface ? "checkmark" : "pencil.tip")
                                        .font(.system(size: 10, weight: .semibold))
                                    Text(drawButtonLabel)
                                        .lineLimit(1)
                                        .fixedSize(horizontal: true, vertical: false)
                                }
                            }
                            .buttonStyle(SecondaryButton())
                            .fixedSize(horizontal: true, vertical: false)
                            .xdiveTooltip(
                                isDrawingOnSurface
                                    ? "Finish drawing on \(projection.spokenName)'s surface (Esc)"
                                    : "Draw directly on \(projection.spokenName)'s live surface",
                                visibleTriggerLabel: drawButtonLabel
                            )
                        }

                        Button {
                            submitComposer()
                        } label: {
                            Text(sending ? "…" : (activeComposer == "drop" ? "Drop" : "Send"))
                                .lineLimit(1)
                                .fixedSize(horizontal: true, vertical: false)
                        }
                        .buttonStyle(PrimaryButton())
                        .fixedSize(horizontal: true, vertical: false)
                        .opacity(canSubmitComposer ? 1.0 : 0.45)
                        .disabled(!canSubmitComposer)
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
                        Button {
                            attachedImageData = nil
                            attachedImagePreview = nil
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.system(size: 12))
                                .foregroundStyle(P.ink3)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Remove attached image")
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
            .padding(.horizontal, 10)
            .padding(.bottom, 10)
            .padding(.top, 2)
        }
        .background(cardShape.fill(isDark ? Color(white: 0.13) : Color.white))
        .overlay(
            cardShape.strokeBorder(
                isSelectedInCanvas ? P.sky.opacity(0.65) : P.glassBorder,
                lineWidth: isSelectedInCanvas ? 1.25 : 0.75
            )
        )
        .shadow(color: Color.black.opacity(isDark ? 0.25 : 0.06), radius: 6, y: 2)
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

            Button {
                drawingState.undo()
            } label: {
                Image(systemName: "arrow.uturn.backward")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(drawingState.hasStrokes ? P.ink : P.ink3)
                    .frame(width: 22, height: 22)
            }
            .buttonStyle(.plain)
            .disabled(!drawingState.hasStrokes)
            .xdiveTooltip("Undo last stroke")
            .accessibilityLabel("Undo stroke")

            Button {
                drawingState.clear()
            } label: {
                Image(systemName: "trash")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(drawingState.hasStrokes ? P.ink : P.ink3)
                    .frame(width: 22, height: 22)
            }
            .buttonStyle(.plain)
            .disabled(!drawingState.hasStrokes)
            .xdiveTooltip("Clear strokes")
            .accessibilityLabel("Clear strokes")

            Button {
                exitDrawingMode()
            } label: {
                Text("Done")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(P.buttonPrimaryText)
                    .padding(.horizontal, 9)
                    .frame(height: 22)
                    .background(Capsule().fill(P.canopy))
            }
            .buttonStyle(.plain)
            .xdiveTooltip("Finish drawing (Esc)", shortcut: "Esc", visibleTriggerLabel: "Done")
            .accessibilityLabel("Finish drawing")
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

    private var quietTileSubtitle: String? {
        if isRemoteWebRTC {
            return tile?.computerID
        }
        if let caption = projection.windowCaption, !caption.isEmpty {
            return caption
        }
        if let label = attachment?.label, !label.isEmpty {
            return label
        }
        return nil
    }

    private var tileActionControlsRow: some View {
        HStack(spacing: 4) {
            if !isRemoteWebRTC {
                surfaceAttachMenu
            }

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
                tooltip: "Drop a note or draw on \(projection.spokenName)'s live surface"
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

            tileActionButton(
                icon: isSinglePiP ? "square.grid.2x2" : "arrow.up.left.and.arrow.down.right",
                label: isSinglePiP ? "Grid" : "Focus",
                active: false,
                showsLabel: showsActionLabels,
                tooltip: isSinglePiP ? "Return to multi-actor grid" : "Focus \(projection.spokenName) in PiP view",
                action: onFocus
            )
        }
    }

    @ViewBuilder
    private var surfaceSourceBadge: some View {
        let isLive = feedState?.isLiveStreaming == true || previewImage != nil
        if isRemoteWebRTC || isLive || hasVirtualDisplay {
            let badgeText = isRemoteWebRTC
                ? (tile?.signalingState == .connected ? "WebRTC" : "Remote")
                : (hasVirtualDisplay ? "Display" : "Live")
            HStack(spacing: 4) {
                if isLive {
                    Circle().fill(P.landed).frame(width: 5, height: 5)
                }
                Text(badgeText)
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(isRemoteWebRTC ? P.sky : (previewImage != nil ? Color.white.opacity(0.92) : P.ink2))
                    .fixedSize(horizontal: true, vertical: false)
            }
            .padding(.horizontal, previewImage != nil ? 6 : 2)
            .frame(height: 18)
            .background {
                if previewImage != nil {
                    RoundedRectangle(cornerRadius: Theme.Radius.chip, style: .continuous)
                        .fill(Color.black.opacity(0.42))
                }
            }
            .xdiveTooltip(sourceBadgeTooltip, visibleTriggerLabel: badgeText)
        }
    }

    private var surfaceAttachMenu: some View {
        Menu {
            if virtualDisplayAvailable {
                if attachment?.providerID == "virtual_display" {
                    Button(role: .destructive) {
                        onDetachSurface()
                    } label: {
                        Label("Detach Virtual Display", systemImage: "display.trianglebadge.exclamationmark")
                    }
                } else {
                    Button {
                        onAttachVirtualDisplay()
                    } label: {
                        Label("Attach Isolated Virtual Display", systemImage: "display")
                    }
                }
            }

            Menu {
                if availableWindows.isEmpty {
                    Text(screenRecordingGranted ? "No eligible background windows" : "Grant Screen Recording in System Settings")
                } else {
                    ForEach(availableWindows.prefix(12), id: \.windowID) { cand in
                        let title = cand.title.trimmingCharacters(in: .whitespacesAndNewlines)
                        let label = title.isEmpty ? cand.appName : "\(cand.appName) — \(title)"
                        Button {
                            onAttachWindow(cand)
                        } label: {
                            HStack {
                                Text(label)
                                if attachment?.windowID == cand.windowID {
                                    Image(systemName: "checkmark")
                                }
                            }
                        }
                    }
                }
                Divider()
                Button {
                    onRefreshWindows()
                } label: {
                    Label("Refresh Window List", systemImage: "arrow.clockwise")
                }
            } label: {
                Label("Pin Background Window", systemImage: "macwindow")
            }

            if attachment != nil {
                Divider()
                Button {
                    onDetachSurface()
                } label: {
                    Label("Use Automatic / Activity View", systemImage: "arrow.uturn.backward")
                }
            }
        } label: {
            Image(systemName: hasVirtualDisplay ? "display" : "rectangle.connected.to.line.below")
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(attachment != nil ? P.canopy : P.ink2)
                .frame(width: 24, height: 24)
                .buttonFace(primary: false, pressed: attachment != nil, cornerRadius: Theme.Radius.chip)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .xdiveTooltip("Choose isolated virtual display or background window for \(projection.spokenName)")
        .accessibilityLabel("Surface source for \(projection.spokenName)")
    }

    private func liveActivityCanvas(isDark: Bool) -> some View {
        let fallbackNote = screenRecordingGranted ? "No display attached" : "Screen Recording off"
        return ZStack {
            LinearGradient(
                colors: isDark
                    ? [Color(white: 0.145), Color(white: 0.105)]
                    : [Color(red: 0.96, green: 0.965, blue: 0.975), Color(red: 0.935, green: 0.942, blue: 0.958)],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
            VStack(alignment: .leading, spacing: 6) {
                Spacer(minLength: 24)
                Text(projection.activitySummary)
                    .font(.system(size: isSinglePiP ? 14 : 12, weight: .medium))
                    .foregroundStyle(P.ink)
                    .lineLimit(isSinglePiP ? 4 : 2)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 4)
                HStack(spacing: 6) {
                    Text(fallbackNote)
                        .font(.system(size: 10))
                        .foregroundStyle(P.ink3)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    Spacer(minLength: 4)
                    if virtualDisplayAvailable && screenRecordingGranted && attachment == nil && !isRemoteWebRTC {
                        Button(SurfaceTileActionLayout.attachDisplayLabel) {
                            onAttachVirtualDisplay()
                        }
                        .font(.system(size: 10.5, weight: .medium))
                        .buttonStyle(SecondaryButton())
                        .fixedSize(horizontal: true, vertical: false)
                        .xdiveTooltip("Attach an isolated off-screen virtual display for \(projection.spokenName)", visibleTriggerLabel: SurfaceTileActionLayout.attachDisplayLabel)
                    }
                }
            }
            .padding(12)
        }
    }

    private func tileActionButton(
        icon: String,
        label: String,
        active: Bool,
        showsLabel: Bool,
        tooltip: String,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Group {
                if showsLabel {
                    HStack(spacing: 3.5) {
                        Image(systemName: icon)
                            .font(.system(size: 10, weight: .semibold))
                        Text(label)
                            .font(.system(size: 11, weight: .medium))
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                    }
                    .padding(.horizontal, 7)
                    .frame(height: 24)
                } else {
                    Image(systemName: icon)
                        .font(.system(size: 10.5, weight: .semibold))
                        .frame(width: 24, height: 24)
                }
            }
            .foregroundStyle(active ? P.ink : P.ink2)
            .buttonFace(primary: false, pressed: active, cornerRadius: Theme.Radius.chip)
        }
        .buttonStyle(TactilePressStyle())
        .fixedSize(horizontal: true, vertical: false)
        .xdiveTooltip(tooltip, visibleTriggerLabel: showsLabel ? label : nil)
        .accessibilityLabel("\(label) \(projection.spokenName)")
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
