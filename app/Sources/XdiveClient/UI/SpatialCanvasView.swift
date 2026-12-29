import AppKit
import Combine
import CoreGraphics
import Foundation
import SwiftUI

public struct SpatialTilePlacement: Identifiable, Equatable, Codable, Sendable {
    public let id: String
    public var x: CGFloat
    public var y: CGFloat
    public var width: CGFloat
    public var height: CGFloat
    public var zIndex: Int

    public init(id: String, x: CGFloat, y: CGFloat, width: CGFloat, height: CGFloat, zIndex: Int = 1) {
        self.id = id
        self.x = x.isFinite ? x : 0
        self.y = y.isFinite ? y : 0
        self.width = max(120, width.isFinite ? width : 0)
        self.height = max(32, height.isFinite ? height : 0)
        self.zIndex = zIndex
    }

    public var frame: CGRect {
        CGRect(x: x, y: y, width: width, height: height)
    }

    public var center: CGPoint {
        CGPoint(x: x + width / 2, y: y + height / 2)
    }
}

public enum SpatialCanvasMath {
    public static func clampZoom(_ value: CGFloat) -> CGFloat {
        guard value.isFinite else { return 1.0 }
        // A wall of many screens may need much less than 25% to fit.
        return min(2.5, max(0.001, value))
    }

    public static let spacing: CGFloat = 28

    public static func flow(_ tiles: [(id: String, size: CGSize)], spacing: CGFloat = SpatialCanvasMath.spacing) -> [String: SpatialTilePlacement] {
        let gap = max(0, spacing)
        let places = tiles.enumerated().map { index, tile in
            SpatialTilePlacement(id: tile.id, x: 0, y: 0, width: tile.size.width, height: tile.size.height, zIndex: index + 1)
        }
        let area = places.reduce(CGFloat.zero) { $0 + ($1.width + gap) * ($1.height + gap) }
        let across = (area * 1.6).squareRoot()
        var x: CGFloat = 0, y: CGFloat = 0, rowHeight: CGFloat = 0, width: CGFloat = 0
        var result: [String: SpatialTilePlacement] = [:]
        for var place in places {
            // Break at the nearer edge of the tile. Short rows get a line of their own below the pictures.
            if x > 0 && (x + place.width / 2 > across || place.height < rowHeight / 2) {
                y += rowHeight + gap
                x = 0
                rowHeight = 0
            }
            place.x = x
            place.y = y
            result[place.id] = place
            width = max(width, x + place.width)
            rowHeight = max(rowHeight, place.height)
            x += place.width + gap
        }
        return result.mapValues { place in
            var centered = place
            centered.x -= width / 2
            centered.y -= (y + rowHeight) / 2
            return centered
        }
    }

    /// Union bounding rectangle enclosing all spatial tiles.
    public static func boundingRect(of placements: [SpatialTilePlacement]) -> CGRect? {
        guard let first = placements.first else { return nil }
        return placements.dropFirst().reduce(first.frame) { $0.union($1.frame) }
    }

    /// Convert a point in viewport screen space to world canvas space.
    public static func screenToCanvas(
        _ screenPoint: CGPoint,
        panOffset: CGSize,
        zoom: CGFloat,
        viewportSize: CGSize
    ) -> CGPoint {
        let safeZoom = clampZoom(zoom)
        let cx = viewportSize.width / 2
        let cy = viewportSize.height / 2
        return CGPoint(
            x: (screenPoint.x - cx - panOffset.width) / safeZoom,
            y: (screenPoint.y - cy - panOffset.height) / safeZoom
        )
    }

    /// Convert a point in world canvas space to viewport screen space.
    public static func canvasToScreen(
        _ canvasPoint: CGPoint,
        panOffset: CGSize,
        zoom: CGFloat,
        viewportSize: CGSize
    ) -> CGPoint {
        let safeZoom = clampZoom(zoom)
        let cx = viewportSize.width / 2
        let cy = viewportSize.height / 2
        return CGPoint(
            x: cx + panOffset.width + canvasPoint.x * safeZoom,
            y: cy + panOffset.height + canvasPoint.y * safeZoom
        )
    }

    /// Zoom toward `anchor` in viewport coordinates so the world point under `anchor` stays stationary.
    public static func zoomAround(
        anchor: CGPoint,
        currentPan: CGSize,
        currentZoom: CGFloat,
        targetZoom: CGFloat,
        viewportSize: CGSize
    ) -> (pan: CGSize, zoom: CGFloat) {
        let oldZoom = clampZoom(currentZoom)
        let newZoom = clampZoom(targetZoom)
        let worldAtAnchor = screenToCanvas(anchor, panOffset: currentPan, zoom: oldZoom, viewportSize: viewportSize)
        let cx = viewportSize.width / 2
        let cy = viewportSize.height / 2
        let newPan = CGSize(
            width: anchor.x - cx - worldAtAnchor.x * newZoom,
            height: anchor.y - cy - worldAtAnchor.y * newZoom
        )
        return (newPan, newZoom)
    }

    /// Compute `(pan, zoom)` that frames all tiles neatly inside `viewportSize` with `padding`.
    public static func fitAll(
        placements: [SpatialTilePlacement],
        viewportSize: CGSize,
        padding: CGFloat = 44
    ) -> (pan: CGSize, zoom: CGFloat) {
        guard let bounds = boundingRect(of: placements),
              viewportSize.width > 0,
              viewportSize.height > 0 else {
            return (.zero, 1.0)
        }
        let availW = max(1, viewportSize.width - padding * 2)
        let availH = max(1, viewportSize.height - padding * 2)
        let scaleX = availW / max(1, bounds.width)
        let scaleY = availH / max(1, bounds.height)
        let fittedZoom = clampZoom(min(1.0, min(scaleX, scaleY)))
        let pan = CGSize(
            width: -bounds.midX * fittedZoom,
            height: -bounds.midY * fittedZoom
        )
        return (pan, fittedZoom)
    }
}

@MainActor
public final class SpatialCanvasState: ObservableObject {
    @Published public var zoom: CGFloat = 1 { didSet { saveSoon() } }
    @Published public var panOffset: CGSize = .zero { didSet { saveSoon() } }
    @Published public var placements: [String: SpatialTilePlacement] = [:] { didSet { saveSoon() } }

    private struct Saved: Codable {
        // Oldest absence first, then the ones still here.
        let places: [SpatialTilePlacement]
        let pan: CGSize
        let zoom: CGFloat
    }

    private let store: UserDefaults?
    private let key: String
    private var pending: Task<Void, Never>?
    private var order: [String] = []
    private var present: [String] = []
    private var needsFit = false

    public init(store: UserDefaults? = nil, key: String = "") {
        self.store = store
        self.key = key
        guard let data = store?.data(forKey: key),
              let saved = try? JSONDecoder().decode(Saved.self, from: data),
              Set(saved.places.map(\.id)).count == saved.places.count,
              saved.places.allSatisfy({ $0.width >= 120 && $0.height >= 32 && $0.zIndex < Int.max }),
              saved.zoom == SpatialCanvasMath.clampZoom(saved.zoom) else { return }
        order = saved.places.map(\.id)
        placements = Dictionary(uniqueKeysWithValues: saved.places.map { ($0.id, $0) })
        panOffset = saved.pan
        zoom = saved.zoom
    }

    private func saveSoon() {
        guard store != nil, pending == nil else { return }
        pending = Task {
            do { try await Task.sleep(for: .milliseconds(500)) } catch { return }
            saveNow()
        }
    }

    public func saveNow() {
        guard let store, pending != nil else { return }
        pending?.cancel()
        pending = nil
        let known = Set(order)
        let all = order.compactMap { placements[$0] } + placements.values.filter { !known.contains($0.id) }
        let saved = Saved(places: all, pan: panOffset, zoom: zoom)
        if let data = try? JSONEncoder().encode(saved) { store.set(data, forKey: key) }
    }

    /// Everybody who is here now. Until somebody was put somewhere there is no board, and nobody gets a place.
    public func reconcile(_ tiles: [(id: String, size: CGSize)]) {
        guard !placements.isEmpty else { return }
        present = tiles.map { $0.id }
        let here = Set(present)
        let absent = order.filter { !here.contains($0) }.suffix(300)
        let nextOrder = Array(absent) + present
        var kept: [String: SpatialTilePlacement] = [:]
        for id in absent { kept[id] = placements[id] }

        // Put everybody who came back in place before finding room for newcomers.
        var visible: [SpatialTilePlacement] = []
        for (id, size) in tiles {
            guard let old = placements[id] else { continue }
            let place = SpatialTilePlacement(id: id, x: old.x, y: old.y, width: size.width, height: size.height, zIndex: old.zIndex)
            kept[id] = place
            visible.append(place)
        }
        if visible.isEmpty {
            kept.merge(SpatialCanvasMath.flow(tiles)) { _, new in new }
            needsFit = true
        } else {
            var front = visible.map(\.zIndex).max() ?? 0
            for (id, size) in tiles where kept[id] == nil {
                front += 1
                var place = SpatialTilePlacement(id: id, x: 0, y: 0, width: size.width, height: size.height, zIndex: front)
                let gap = SpatialCanvasMath.spacing
                // Try the gaps to the right, one row at a time. The rightmost edge is always free.
                for other in visible.sorted(by: { ($0.y, $0.x) < ($1.y, $1.x) }) {
                    place.x = other.frame.maxX + gap
                    place.y = other.y
                    if !visible.contains(where: { $0.frame.intersects(place.frame) }) { break }
                }
                kept[id] = place
                visible.append(place)
            }
        }
        guard order != nextOrder || placements != kept else { return }
        order = nextOrder
        placements = kept
    }

    func fitOnce(_ viewport: CGSize) {
        if needsFit { fitAll(viewportSize: viewport) }
    }

    /// Everybody as they stand in the window now, measured from its middle.
    public func take(_ places: [SpatialTilePlacement]) {
        placements = Dictionary(places.map { ($0.id, $0) }) { first, _ in first }
        order = places.map(\.id)
        (panOffset, zoom, needsFit) = (.zero, 1, false)
    }

    /// Nobody has a place any more.
    public func clear() {
        (placements, order, present) = ([:], [], [])
        (panOffset, zoom, needsFit) = (.zero, 1, false)
    }

    public func bringToFront(id: String) {
        let front = placements.values.map(\.zIndex).max() ?? 0
        placements[id]?.zIndex = front + 1
    }

    public func setZoomScale(_ targetZoom: CGFloat, around anchor: CGPoint? = nil, viewportSize: CGSize) {
        let resolvedAnchor = anchor ?? CGPoint(x: viewportSize.width / 2, y: viewportSize.height / 2)
        let updated = SpatialCanvasMath.zoomAround(
            anchor: resolvedAnchor,
            currentPan: panOffset,
            currentZoom: zoom,
            targetZoom: targetZoom,
            viewportSize: viewportSize
        )
        panOffset = updated.pan
        zoom = updated.zoom
    }

    /// Pinch zooms about the fingers: the world point under `anchor` stays under it.
    public func pinch(from startZoom: CGFloat, magnification: CGFloat, at anchor: CGPoint, viewportSize: CGSize) {
        setZoomScale(startZoom * magnification, around: anchor, viewportSize: viewportSize)
    }

    public func fitAll(viewportSize: CGSize) {
        guard !present.isEmpty, viewportSize.width > 0, viewportSize.height > 0 else { return }
        let fitted = SpatialCanvasMath.fitAll(placements: present.compactMap { placements[$0] }, viewportSize: viewportSize)
        panOffset = fitted.pan
        zoom = fitted.zoom
        needsFit = false
    }
}

public struct SpatialCanvasView<TileItem: Identifiable, TileContent: View>: View where TileItem.ID == String {
    public let items: [TileItem]
    @ObservedObject public var canvasState: SpatialCanvasState
    public let size: (TileItem) -> CGSize
    public let onCleanUp: () -> Void
    public let tileContent: (TileItem) -> TileContent

    @Environment(\.colorScheme) private var colorScheme
    @ViewState private var dragStartPan: CGSize? = nil
    @ViewState private var dragStart: (id: String, origin: CGPoint)? = nil
    @ViewState private var pinchStartZoom: CGFloat? = nil

    public init(
        items: [TileItem],
        canvasState: SpatialCanvasState,
        size: @escaping (TileItem) -> CGSize,
        onCleanUp: @escaping () -> Void,
        @ViewBuilder tileContent: @escaping (TileItem) -> TileContent
    ) {
        self.items = items
        self.canvasState = canvasState
        self.size = size
        self.onCleanUp = onCleanUp
        self.tileContent = tileContent
    }

    public var body: some View {
        GeometryReader { proxy in
            let viewport = proxy.size
            let tiles = items.map { (id: $0.id, size: size($0)) }
            ZStack {
                spatialDotBackground()
                    .contentShape(Rectangle())
                    .gesture(DragGesture(minimumDistance: 2).onChanged { value in
                        let base = dragStartPan ?? canvasState.panOffset
                        dragStartPan = base
                        canvasState.panOffset = CGSize(width: base.width + value.translation.width, height: base.height + value.translation.height)
                    }.onEnded { _ in dragStartPan = nil })

                ForEach(items) { item in
                    if let place = canvasState.placements[item.id] {
                        tileContent(item)
                            .frame(width: place.width, height: place.height, alignment: .topLeading)
                            .contentShape(Rectangle())
                            .highPriorityGesture(move(place))
                            .scaleEffect(canvasState.zoom)
                            .position(SpatialCanvasMath.canvasToScreen(place.center, panOffset: canvasState.panOffset,
                                                                      zoom: canvasState.zoom, viewportSize: viewport))
                            .zIndex(Double(place.zIndex))
                    }
                }
            }
            .frame(width: viewport.width, height: viewport.height)
            .clipped()
            .contentShape(Rectangle())
            .simultaneousGesture(MagnifyGesture().onChanged { value in
                let base = pinchStartZoom ?? canvasState.zoom
                pinchStartZoom = base
                canvasState.pinch(from: base, magnification: value.magnification, at: value.startLocation, viewportSize: viewport)
            }.onEnded { _ in pinchStartZoom = nil })
            .overlay { CanvasWheel(state: canvasState) }
            .overlay(alignment: .bottomTrailing) {
                spatialHudBar(viewport: viewport, showLabels: viewport.width >= 480).padding(12)
            }
            .onChange(of: tiles.map { $0.id }, initial: true) {
                canvasState.reconcile(tiles)
                canvasState.fitOnce(viewport)
            }
            .onChange(of: tiles.map { $0.size }) { canvasState.reconcile(tiles) }
            .onChange(of: viewport) { canvasState.fitOnce(viewport) }
            .onDisappear {
                dragStart = nil
                canvasState.saveNow()
            }
        }
    }

    private func move(_ place: SpatialTilePlacement) -> some Gesture {
        // A click still belongs to the button. Measure in the window so moving the tile doesn't move the start.
        DragGesture(minimumDistance: 6, coordinateSpace: .global)
            .onChanged { value in
                if dragStart?.id != place.id {
                    dragStart = (place.id, place.frame.origin)
                    canvasState.bringToFront(id: place.id)
                }
                guard let start = dragStart?.origin, var moved = canvasState.placements[place.id] else { return }
                moved.x = start.x + value.translation.width / canvasState.zoom
                moved.y = start.y + value.translation.height / canvasState.zoom
                canvasState.placements[place.id] = moved
            }
            .onEnded { _ in dragStart = nil }
    }

    private func spatialDotBackground() -> some View {
        let isDark = colorScheme == .dark
        let step = max(14, 26 * canvasState.zoom)
        let dotColor = isDark ? Color.white.opacity(0.085) : Color.black.opacity(0.085)
        let bgColor = isDark ? Color(white: 0.065) : Color(white: 0.955)

        return Canvas { context, size in
            context.fill(Path(CGRect(origin: .zero, size: size)), with: .color(bgColor))
            let ox = (size.width / 2 + canvasState.panOffset.width).truncatingRemainder(dividingBy: step)
            let oy = (size.height / 2 + canvasState.panOffset.height).truncatingRemainder(dividingBy: step)
            let startX = ox >= 0 ? ox - step : ox
            let startY = oy >= 0 ? oy - step : oy
            var x = startX
            while x <= size.width + step {
                var y = startY
                while y <= size.height + step {
                    let dotRect = CGRect(x: x - 1, y: y - 1, width: 2, height: 2)
                    context.fill(Path(ellipseIn: dotRect), with: .color(dotColor))
                    y += step
                }
                x += step
            }
        }
        .accessibilityHidden(true)
    }

    private func spatialHudBar(viewport: CGSize, showLabels: Bool) -> some View {
        let zoomPct = Double(canvasState.zoom).formatted(.percent.precision(.fractionLength(0...1)))
        return HStack(spacing: 4) {
            hudButton(icon: "minus", label: nil, tooltip: "Zoom out") {
                withAnimation(Theme.Motion.snappy) {
                    canvasState.setZoomScale(max(canvasState.zoom / 2, canvasState.zoom - 0.2), viewportSize: viewport)
                }
            }

            ScreenLookTactileButton(
                title: zoomPct,
                variant: .subtle,
                tooltip: "Reset zoom to 100%",
                action: {
                    withAnimation(Theme.Motion.snappy) {
                        canvasState.setZoomScale(1.0, viewportSize: viewport)
                    }
                }
            )

            hudButton(icon: "plus", label: nil, tooltip: "Zoom in") {
                withAnimation(Theme.Motion.snappy) {
                    canvasState.setZoomScale(canvasState.zoom + 0.2, viewportSize: viewport)
                }
            }

            Rectangle()
                .fill(Theme.Palette.hairline)
                .frame(width: 0.5, height: 14)
                .padding(.horizontal, 2)

            hudButton(
                icon: "arrow.up.left.and.arrow.down.right",
                label: showLabels ? "Fit" : nil,
                tooltip: "See everything"
            ) {
                withAnimation(Theme.Motion.snappy) {
                    canvasState.fitAll(viewportSize: viewport)
                }
            }

            hudButton(
                icon: "rectangle.3.group",
                label: showLabels ? "Clean up" : nil,
                tooltip: "Put them in order",
                action: onCleanUp
            )
        }
        .padding(.horizontal, 6)
        .frame(height: ScreenLookControlMetrics.height)
        .background(
            RoundedRectangle(cornerRadius: Theme.Radius.button, style: .continuous)
                .fill(Theme.Palette.surface.opacity(0.94))
        )
        .overlay(
            RoundedRectangle(cornerRadius: Theme.Radius.button, style: .continuous)
                .strokeBorder(Theme.Palette.glassBorder, lineWidth: 0.5)
        )
        .shadow(color: Color.black.opacity(0.12), radius: 8, y: 3)
    }

    private func hudButton(
        icon: String,
        label: String?,
        tooltip: String,
        action: @escaping () -> Void
    ) -> some View {
        ScreenLookTactileButton(
            title: label,
            symbol: icon,
            variant: .subtle,
            tooltip: tooltip,
            action: action
        )
        .accessibilityLabel(tooltip)
    }
}

/// Only a wheel event hits this view. AppKit removes it with the board, with no window-wide listener.
private struct CanvasWheel: NSViewRepresentable {
    let state: SpatialCanvasState

    func makeNSView(context: Context) -> WheelView { WheelView() }
    func updateNSView(_ view: WheelView, context: Context) { view.state = state }

    final class WheelView: NSView {
        weak var state: SpatialCanvasState?
        override var isFlipped: Bool { true }

        override func hitTest(_ point: NSPoint) -> NSView? {
            NSApp.currentEvent?.type == .scrollWheel ? super.hitTest(point) : nil
        }

        override func scrollWheel(with event: NSEvent) {
            let point = convert(event.locationInWindow, from: nil)
            guard let state, event.window === window, visibleRect.contains(point) else {
                super.scrollWheel(with: event)
                return
            }
            let step: CGFloat = event.hasPreciseScrollingDeltas ? 1 : 12
            let dy = event.scrollingDeltaY * step
            if event.modifierFlags.contains(.command) {
                state.setZoomScale(state.zoom * exp(dy / 240), around: point, viewportSize: bounds.size)
            } else {
                state.panOffset = CGSize(width: state.panOffset.width + event.scrollingDeltaX * step, height: state.panOffset.height + dy)
            }
        }
    }
}
