import AppKit
import ScreenLookMacChrome
import SwiftUI
import TrillionScreens
import XdiveClient
import XdiveCore

/// Who an app can be handed to: a desktop, or an AI that gets one when the app arrives.
enum HandOverTarget: Hashable {
    case desktop(String)
    case actor(String)

    init(_ tile: SurfaceTile) { self = tile.desktop.map { .desktop($0.id) } ?? .actor(tile.actor.id) }
}

/// Hands an app to an AI. The person carries a window up into the menu bar, the desktops slide out, and it is let go on one.
/// Letting go on a picture in the wall does the same. The person's own hand is the yes: a drag an AI makes does nothing here.
@MainActor
final class HandOver {
    private let viewer: SurfaceViewerController
    private let places: any SurfacePlaces
    private let shelf: HandOverShelfPanel?
    private var drag: WindowDrag?
    private var monitors: [Any] = []
    /// The screen the shelf is out on, and where each picture is on it.
    private(set) var open: (screen: CGRect, layout: ShelfLayout, tiles: [SurfaceTile])?

    /// `shelf` is false in tests: nothing is put on the screen.
    init(viewer: SurfaceViewerController, places: any SurfacePlaces = ScreenPlaces(), shelf: Bool = true) {
        self.viewer = viewer
        self.places = places
        self.shelf = shelf ? HandOverShelfPanel() : nil
    }

    var isRunning: Bool { !monitors.isEmpty }

    func start() {
        guard monitors.isEmpty else { return }
        let monitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .leftMouseDragged, .leftMouseUp]) { [weak self] event in
            guard event.cgEvent?.getIntegerValueField(.eventSourceUserData) != Xdive.eventTag else { return }
            let kind = event.type
            MainActor.assumeIsolated {
                guard let self else { return }
                switch kind {
                case .leftMouseDown: self.pressed(at: Displays.pointer)
                case .leftMouseDragged: self.dragged(to: Displays.pointer)
                default: self.released(at: Displays.pointer)
                }
            }
        }
        monitors = [monitor].compactMap { $0 }
    }

    func stop() {
        for monitor in monitors { NSEvent.removeMonitor(monitor) }
        monitors.removeAll()
        drag = nil
        viewer.landing = nil
        viewer.handOverWords = [:]
        closeShelf()
    }

    // MARK: The drag

    func pressed(at point: CGPoint) {
        drag = viewer.canTakeApps ? WindowDrag(at: point, windows: places.windows()) : nil
    }

    func dragged(to point: CGPoint) {
        guard var drag else { return }
        let id = drag.window.windowID
        let carried = drag.follows(point) { places.windows().first { $0.windowID == id }?.frame }
        self.drag = drag
        guard carried else { return }
        if let open {
            // Far below it again: the person changed their mind.
            if point.y > open.screen.minY + open.layout.bottom + 140 { closeShelf() }
        } else if let screen = Displays.containing(point).map({ CGRect(x: $0.x, y: $0.y, width: $0.widthPt, height: $0.heightPt) }),
                  point.y - screen.minY < ShelfLayout.menuBar {
            openShelf(on: screen)
        }
        let landing = target(at: point)
        if viewer.landing != landing { withAnimation(Theme.Motion.snappy) { viewer.landing = landing } }
    }

    func released(at point: CGPoint) {
        guard let drag else { return }
        self.drag = nil
        let target = drag.isCarried ? target(at: point) : nil
        viewer.landing = nil
        guard let target else { return closeShelf() }
        Task { await give(drag.window, to: target) }
    }

    func target(at point: CGPoint) -> HandOverTarget? {
        if let open, let n = open.layout.tiles.firstIndex(where: { $0.offsetBy(dx: open.layout.x(on: open.screen), dy: open.screen.minY + open.layout.top).contains(point) }) {
            return HandOverTarget(open.tiles[n])
        }
        return viewer.wallTarget(at: point)
    }

    // MARK: The shelf

    func openShelf(on screen: CGRect) {
        let takers = viewer.takers()
        let layout = ShelfLayout(count: takers.count, screenWidth: screen.width)
        guard !layout.tiles.isEmpty else { return }
        open = (screen, layout, Array(takers.prefix(layout.tiles.count)))
        viewer.setShelfOpen(true)
        shelf?.slideOut(viewer, layout: layout, screen: screen)
    }

    private func closeShelf() {
        guard open != nil else { return }
        open = nil
        viewer.setShelfOpen(false)
        shelf?.slideBack()
    }

    // MARK: Giving it

    /// Moves the window there, and tells the AI. `window` is as it stood before the drag: that is where it goes back to.
    func give(_ window: PlacedWindow, to target: HandOverTarget) async {
        let app = window.appName
        viewer.handOverWords = [target: "\(app) is on its way"]
        // The app finishes its own side of the drag first.
        try? await Task.sleep(for: .milliseconds(120))
        let landed = await viewer.give(places.windows().first { $0.windowID == window.windowID }, home: window.frame, to: target)
        viewer.handOverWords = [target: landed ? "\(app) is here" : "\(app) didn't move. Try again."]
        // Long enough to see it arrive in the picture.
        try? await Task.sleep(for: .seconds(landed ? 1.4 : 3))
        viewer.handOverWords = [:]
        if drag?.isCarried != true { closeShelf() }
    }
}

// MARK: - Where each picture is

/// The shelf hangs under the menu bar, in the middle. The pointer is tested against the same numbers it is drawn with.
struct ShelfLayout: Equatable {
    static let menuBar: CGFloat = 32
    static let gap: CGFloat = Theme.Space.s16
    static let words: CGFloat = 28

    /// Inside the shelf, from its top-left corner. As many as fit.
    let tiles: [CGRect]
    let size: CGSize
    let top = ShelfLayout.menuBar + Theme.Space.s8

    var bottom: CGFloat { top + size.height }

    init(count: Int, screenWidth: CGFloat) {
        let room = screenWidth - 4 * Self.gap
        let fits = max(0, Int((room + Self.gap) / (150 + Self.gap)))
        let shown = min(count, fits)
        guard shown > 0 else { (tiles, size) = ([], .zero); return }
        let width = min(220, ((room + Self.gap) / CGFloat(shown) - Self.gap).rounded(.down))
        let height = (width / 1.6).rounded() + Self.words
        tiles = (0..<shown).map { CGRect(x: Self.gap + CGFloat($0) * (width + Self.gap), y: Self.gap, width: width, height: height) }
        size = CGSize(width: CGFloat(shown) * (width + Self.gap) + Self.gap, height: height + 2 * Self.gap)
    }

    func x(on screen: CGRect) -> CGFloat { (screen.midX - size.width / 2).rounded() }
}

// MARK: - What it looks like

struct HandOverShelfView: View {
    @ObservedObject var controller: SurfaceViewerController
    let layout: ShelfLayout

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: Theme.Radius.popover, style: .continuous)
        let takers = Array(controller.takers().prefix(layout.tiles.count))
        HStack(spacing: ShelfLayout.gap) {
            ForEach(Array(zip(takers, layout.tiles)), id: \.0.id) { tile, place in
                taker(tile).frame(width: place.width, height: place.height)
            }
        }
        .padding(ShelfLayout.gap)
        .frame(width: layout.size.width, height: layout.size.height, alignment: .leading)
        .background(shape.fill(P.surfaceBase))
        .overlay(shape.strokeBorder(P.hairline, lineWidth: 1))
    }

    private func taker(_ tile: SurfaceTile) -> some View {
        let target = HandOverTarget(tile), lit = controller.landing == target
        let name = tile.desktop?.name ?? ActiveActors.shortName(for: tile.actor.name)
        return VStack(alignment: .leading, spacing: Theme.Space.s8) {
            ZStack {
                if tile.desktop != nil {
                    DesktopPicture(tile: tile)
                } else {
                    DesktopPicture.shape.fill(P.surfaceSunken)
                    ActorIdentityStack(actorId: controller.avatarKey(for: tile.actor), size: 40, status: controller.status(of: tile.actor), provider: ActiveActors.provider(for: tile.actor))
                }
            }
            .aspectRatio(1.6, contentMode: .fit)
            .landingRing(lit)
            Text(controller.handOverWords[target] ?? name)
                .font(T.headline)
                .foregroundStyle(lit ? P.ink : P.ink2)
                .lineLimit(1)
        }
        .scaleEffect(lit ? 1.03 : 1)
    }
}

extension View {
    /// Where an app will land.
    func landingRing(_ lit: Bool) -> some View {
        overlay { DesktopPicture.shape.strokeBorder(lit ? P.canopy : P.hairline, lineWidth: lit ? 3 : 1) }
    }
}

/// It never takes the pointer, the keys or the focus: the person is holding a window.
final class HandOverShelfPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
    private var isOut = false

    init() {
        super.init(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        level = .statusBar
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        ignoresMouseEvents = true
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient, .ignoresCycle]
        setAccessibilityLabel("Let go on a desktop to hand the app over")
    }

    func slideOut(_ controller: SurfaceViewerController, layout: ShelfLayout, screen: CGRect) {
        contentView = NSHostingView(rootView: ScreenOpener.open("screen:xdive/hand-over-shelf") {
            HandOverShelfView(controller: controller, layout: layout)
        })
        // Quartz measures down from the top of the main screen, AppKit up from its bottom.
        let bottomLeft = Displays.toAppKit(CGPoint(x: layout.x(on: screen), y: screen.minY + layout.bottom))
        let rest = CGRect(origin: bottomLeft, size: layout.size)
        setFrame(rest.offsetBy(dx: 0, dy: 24), display: true)
        alphaValue = 0
        isOut = true
        orderFrontRegardless()
        OwnWindows.set(windowNumber, ignoresMouseEvents: true)
        settle(at: rest, alpha: 1)
    }

    func slideBack() {
        isOut = false
        settle(at: frame.offsetBy(dx: 0, dy: 24), alpha: 0) { [weak self] in
            guard let self, !self.isOut else { return }
            self.orderOut(nil)
            self.contentView = nil
        }
    }

    private func settle(at place: CGRect, alpha: CGFloat, then done: (@MainActor @Sendable () -> Void)? = nil) {
        NSAnimationContext.runAnimationGroup { context in
            context.duration = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? 0 : Theme.Duration.overlayEnter
            context.timingFunction = CAMediaTimingFunction(name: .easeOut)
            animator().setFrame(place, display: true)
            animator().alphaValue = alpha
        } completionHandler: {
            MainActor.assumeIsolated { done?() }
        }
    }
}
