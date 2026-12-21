import AppKit
import Combine
import CoreGraphics
import Foundation
import SwiftUI

// MARK: - Spatial Canvas Placement & Deterministic Geometry (Phase S3)

/// One tile's spatial placement on the multi-actor Spatial Canvas board.
public struct SpatialTilePlacement: Identifiable, Equatable, Codable, Sendable {
    public let id: String
    public var x: CGFloat
    public var y: CGFloat
    public var width: CGFloat
    public var height: CGFloat
    public var zIndex: Int
    public var pinned: Bool

    public init(
        id: String,
        x: CGFloat,
        y: CGFloat,
        width: CGFloat = SpatialCanvasMetrics.defaultTileSize.width,
        height: CGFloat = SpatialCanvasMetrics.defaultTileSize.height,
        zIndex: Int = 1,
        pinned: Bool = false
    ) {
        self.id = id
        self.x = x.isFinite ? x : 0
        self.y = y.isFinite ? y : 0
        self.width = max(SpatialCanvasMetrics.minTileWidth, width.isFinite ? width : SpatialCanvasMetrics.defaultTileSize.width)
        self.height = max(SpatialCanvasMetrics.minTileHeight, height.isFinite ? height : SpatialCanvasMetrics.defaultTileSize.height)
        self.zIndex = zIndex
        self.pinned = pinned
    }

    public var frame: CGRect {
        CGRect(x: x, y: y, width: width, height: height)
    }

    public var center: CGPoint {
        CGPoint(x: x + width / 2, y: y + height / 2)
    }
}

/// Pure, unit-testable layout & HUD constants guaranteeing zero clipped controls on Spatial Canvas.
public enum SpatialCanvasMetrics {
    public static let minZoom: CGFloat = 0.25
    public static let maxZoom: CGFloat = 2.50
    public static let zoomStep: CGFloat = 0.20
    public static let defaultTileSize = CGSize(width: 400, height: 268)
    public static let minTileWidth: CGFloat = 260
    public static let minTileHeight: CGFloat = 180
    public static let defaultSpacing: CGFloat = 28
    public static let fitPadding: CGFloat = 44
    /// Minimum width at which full HUD labels show; below this, buttons switch to crisp icon-only pills.
    public static let compactHudThresholdWidth: CGFloat = 480

    public static func showsHudTextLabels(forViewportWidth width: CGFloat) -> Bool {
        width >= compactHudThresholdWidth
    }
}

/// Pure deterministic math for Spatial Canvas pan, zoom-around-anchor, auto-layout, and fit-all framing.
public enum SpatialCanvasMath {
    public static func clampZoom(_ value: CGFloat) -> CGFloat {
        guard value.isFinite else { return 1.0 }
        return min(SpatialCanvasMetrics.maxZoom, max(SpatialCanvasMetrics.minZoom, value))
    }

    /// Deterministic non-overlapping grid placement for `tileIDs` centered around the canvas origin.
    public static func autoLayout(
        tileIDs: [String],
        tileSize: CGSize = SpatialCanvasMetrics.defaultTileSize,
        spacing: CGFloat = SpatialCanvasMetrics.defaultSpacing,
        columns: Int? = nil
    ) -> [String: SpatialTilePlacement] {
        guard !tileIDs.isEmpty else { return [:] }
        let resolvedCols: Int
        if let columns, columns > 0 {
            resolvedCols = columns
        } else {
            switch tileIDs.count {
            case 1: resolvedCols = 1
            case 2: resolvedCols = 2
            case 3, 4: resolvedCols = 2
            default: resolvedCols = 3
            }
        }
        let rows = Int(ceil(Double(tileIDs.count) / Double(resolvedCols)))
        let totalW = CGFloat(min(resolvedCols, tileIDs.count)) * tileSize.width
            + CGFloat(max(0, min(resolvedCols, tileIDs.count) - 1)) * spacing
        let totalH = CGFloat(rows) * tileSize.height + CGFloat(max(0, rows - 1)) * spacing
        let startX = -totalW / 2
        let startY = -totalH / 2

        var result: [String: SpatialTilePlacement] = [:]
        for (idx, id) in tileIDs.enumerated() {
            let col = idx % resolvedCols
            let row = idx / resolvedCols
            let x = startX + CGFloat(col) * (tileSize.width + spacing)
            let y = startY + CGFloat(row) * (tileSize.height + spacing)
            result[id] = SpatialTilePlacement(
                id: id,
                x: x,
                y: y,
                width: tileSize.width,
                height: tileSize.height,
                zIndex: idx + 1
            )
        }
        return result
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
        padding: CGFloat = SpatialCanvasMetrics.fitPadding
    ) -> (pan: CGSize, zoom: CGFloat) {
        guard let bounds = boundingRect(of: placements),
              viewportSize.width > 0,
              viewportSize.height > 0 else {
            return (.zero, 1.0)
        }
        let availW = max(60, viewportSize.width - padding * 2)
        let availH = max(60, viewportSize.height - padding * 2)
        let scaleX = availW / max(1, bounds.width)
        let scaleY = availH / max(1, bounds.height)
        let fittedZoom = clampZoom(min(1.0, min(scaleX, scaleY)))
        let pan = CGSize(
            width: -bounds.midX * fittedZoom,
            height: -bounds.midY * fittedZoom
        )
        return (pan, fittedZoom)
    }

    /// Compute `(pan, zoom)` centering one tile cleanly in the viewport.
    public static func centerOn(
        placement: SpatialTilePlacement,
        viewportSize: CGSize,
        targetZoom: CGFloat = 1.0
    ) -> (pan: CGSize, zoom: CGFloat) {
        let z = clampZoom(targetZoom)
        let pan = CGSize(
            width: -placement.center.x * z,
            height: -placement.center.y * z
        )
        return (pan, z)
    }
}

// MARK: - Observable Spatial Canvas State

@MainActor
public final class SpatialCanvasState: ObservableObject {
    @Published public var zoom: CGFloat = 1.0
    @Published public var panOffset: CGSize = .zero
    @Published public var placements: [String: SpatialTilePlacement] = [:]
    @Published public var selectedTileID: String? = nil
    @Published public var followActorID: String? = nil

    private var nextZIndex: Int = 1

    public init(
        zoom: CGFloat = 1.0,
        panOffset: CGSize = .zero,
        placements: [String: SpatialTilePlacement] = [:]
    ) {
        self.zoom = SpatialCanvasMath.clampZoom(zoom)
        self.panOffset = panOffset
        self.placements = placements
        self.nextZIndex = (placements.values.map(\.zIndex).max() ?? 0) + 1
    }

    /// Reconciles active tile IDs while preserving existing user-dragged placements
    /// and placing any newly joined local or remote actor tiles cleanly without overlap.
    public func reconcile(tileIDs: [String]) {
        let activeSet = Set(tileIDs)
        for existingID in Array(placements.keys) where !activeSet.contains(existingID) {
            placements.removeValue(forKey: existingID)
        }
        if let selectedTileID, !activeSet.contains(selectedTileID) {
            self.selectedTileID = nil
        }

        let missing = tileIDs.filter { placements[$0] == nil }
        guard !missing.isEmpty else { return }

        if placements.isEmpty {
            let fresh = SpatialCanvasMath.autoLayout(tileIDs: tileIDs)
            placements = fresh
            nextZIndex = (fresh.values.map(\.zIndex).max() ?? 0) + 1
            return
        }

        let existingBounds = SpatialCanvasMath.boundingRect(of: Array(placements.values))
        var cursorX = (existingBounds?.maxX ?? 0) + SpatialCanvasMetrics.defaultSpacing
        let cursorY = existingBounds?.minY ?? (-SpatialCanvasMetrics.defaultTileSize.height / 2)
        for id in missing {
            placements[id] = SpatialTilePlacement(
                id: id,
                x: cursorX,
                y: cursorY,
                width: SpatialCanvasMetrics.defaultTileSize.width,
                height: SpatialCanvasMetrics.defaultTileSize.height,
                zIndex: nextZIndex
            )
            nextZIndex += 1
            cursorX += SpatialCanvasMetrics.defaultTileSize.width + SpatialCanvasMetrics.defaultSpacing
        }
    }

    public func autoArrange(tileIDs: [String], viewportSize: CGSize? = nil) {
        let fresh = SpatialCanvasMath.autoLayout(tileIDs: tileIDs)
        placements = fresh
        nextZIndex = (fresh.values.map(\.zIndex).max() ?? 0) + 1
        if let viewportSize, viewportSize.width > 0, viewportSize.height > 0 {
            fitAll(viewportSize: viewportSize)
        } else {
            panOffset = .zero
            zoom = 1.0
        }
    }

    public func bringToFront(id: String) {
        guard var placement = placements[id] else { return }
        placement.zIndex = nextZIndex
        nextZIndex += 1
        placements[id] = placement
        selectedTileID = id
    }

    public func moveTile(id: String, byScreenDelta delta: CGSize) {
        guard var placement = placements[id] else { return }
        let safeZoom = SpatialCanvasMath.clampZoom(zoom)
        placement.x += delta.width / safeZoom
        placement.y += delta.height / safeZoom
        placements[id] = placement
    }

    public func pan(by delta: CGSize) {
        panOffset = CGSize(
            width: panOffset.width + delta.width,
            height: panOffset.height + delta.height
        )
    }

    public func zoomBy(_ deltaStep: CGFloat, around anchor: CGPoint? = nil, viewportSize: CGSize) {
        let target = SpatialCanvasMath.clampZoom(zoom + deltaStep)
        let resolvedAnchor = anchor ?? CGPoint(x: viewportSize.width / 2, y: viewportSize.height / 2)
        let updated = SpatialCanvasMath.zoomAround(
            anchor: resolvedAnchor,
            currentPan: panOffset,
            currentZoom: zoom,
            targetZoom: target,
            viewportSize: viewportSize
        )
        panOffset = updated.pan
        zoom = updated.zoom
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

    public func fitAll(viewportSize: CGSize) {
        let fitted = SpatialCanvasMath.fitAll(
            placements: Array(placements.values),
            viewportSize: viewportSize
        )
        panOffset = fitted.pan
        zoom = fitted.zoom
    }

    public func centerOn(tileID: String, viewportSize: CGSize, targetZoom: CGFloat? = nil) {
        guard let placement = placements[tileID] else { return }
        bringToFront(id: tileID)
        let updated = SpatialCanvasMath.centerOn(
            placement: placement,
            viewportSize: viewportSize,
            targetZoom: targetZoom ?? max(0.85, zoom)
        )
        panOffset = updated.pan
        zoom = updated.zoom
    }

    public func resetView() {
        panOffset = .zero
        zoom = 1.0
        followActorID = nil
    }

    public func setFollowActor(_ actorID: String?) {
        let trimmed = actorID?.trimmingCharacters(in: .whitespacesAndNewlines)
        followActorID = (trimmed?.isEmpty == false) ? trimmed : nil
    }

    public func toggleFollowActor(_ actorID: String?) {
        let trimmed = actorID?.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let candidate = (trimmed?.isEmpty == false ? trimmed : nil) else {
            followActorID = nil
            return
        }
        followActorID = (followActorID == candidate) ? nil : candidate
    }

    /// Smoothly pans the spatial camera so `worldPoint` stays centered when following `actorID`.
    public func applyActorCursor(actorID: String, worldPoint: CGPoint, viewportSize: CGSize) {
        guard followActorID == actorID,
              viewportSize.width > 0,
              viewportSize.height > 0 else { return }
        let z = SpatialCanvasMath.clampZoom(zoom)
        panOffset = CGSize(
            width: -worldPoint.x * z,
            height: -worldPoint.y * z
        )
    }
}

// MARK: - Spatial Canvas Multi-Tile SwiftUI View

/// Smooth pan/zoom spatial board of all live actor tiles (local human, local AI, and remote WebRTC peers).
/// Zero clipped controls at every supported window width; uses `@ViewState` for Command Line Tools compatibility.
public struct SpatialCanvasView<TileItem: Identifiable, TileContent: View>: View where TileItem.ID == String {
    public let items: [TileItem]
    @ObservedObject public var canvasState: SpatialCanvasState
    public var stickers: [StickerPlacement]
    public var onSelectSticker: ((String?) -> Void)?
    public var onMoveSticker: ((String, CGPoint) -> Void)?
    public var onResizeSticker: ((String, CGSize) -> Void)?
    public var onDeleteSticker: ((String) -> Void)?
    public let tileContent: (TileItem, SpatialTilePlacement, Bool) -> TileContent

    @Environment(\.colorScheme) private var colorScheme
    @ViewState private var dragStartPan: CGSize? = nil
    @ViewState private var activeTileDragStart: [String: CGPoint] = [:]
    @ViewState private var pinchStartZoom: CGFloat? = nil
    @ViewState private var didInitialFit: Bool = false
    @ViewState private var selectedStickerID: String? = nil

    public init(
        items: [TileItem],
        canvasState: SpatialCanvasState,
        stickers: [StickerPlacement] = [],
        onSelectSticker: ((String?) -> Void)? = nil,
        onMoveSticker: ((String, CGPoint) -> Void)? = nil,
        onResizeSticker: ((String, CGSize) -> Void)? = nil,
        onDeleteSticker: ((String) -> Void)? = nil,
        @ViewBuilder tileContent: @escaping (TileItem, SpatialTilePlacement, Bool) -> TileContent
    ) {
        self.items = items
        self.canvasState = canvasState
        self.stickers = stickers
        self.onSelectSticker = onSelectSticker
        self.onMoveSticker = onMoveSticker
        self.onResizeSticker = onResizeSticker
        self.onDeleteSticker = onDeleteSticker
        self.tileContent = tileContent
    }

    private var orderedItems: [TileItem] {
        items.sorted { lhs, rhs in
            let zl = canvasState.placements[lhs.id]?.zIndex ?? 0
            let zr = canvasState.placements[rhs.id]?.zIndex ?? 0
            if zl != zr { return zl < zr }
            return lhs.id < rhs.id
        }
    }

    public var body: some View {
        GeometryReader { proxy in
            let viewport = proxy.size
            let showLabels = SpatialCanvasMetrics.showsHudTextLabels(forViewportWidth: viewport.width)

            ZStack {
                spatialDotBackground(viewport: viewport)
                    .contentShape(Rectangle())
                    .gesture(
                        DragGesture(minimumDistance: 2)
                            .onChanged { value in
                                if dragStartPan == nil {
                                    dragStartPan = canvasState.panOffset
                                }
                                if let base = dragStartPan {
                                    canvasState.panOffset = CGSize(
                                        width: base.width + value.translation.width,
                                        height: base.height + value.translation.height
                                    )
                                }
                            }
                            .onEnded { _ in
                                dragStartPan = nil
                            }
                    )
                    .gesture(
                        MagnificationGesture()
                            .onChanged { mag in
                                if pinchStartZoom == nil {
                                    pinchStartZoom = canvasState.zoom
                                }
                                if let base = pinchStartZoom {
                                    canvasState.setZoomScale(base * mag, viewportSize: viewport)
                                }
                            }
                            .onEnded { _ in
                                pinchStartZoom = nil
                            }
                    )

                // World layer containing every local & remote actor tile at its spatial coordinates
                ForEach(orderedItems, id: \.id) { item in
                    if let placement = canvasState.placements[item.id] {
                        let screenCenter = SpatialCanvasMath.canvasToScreen(
                            placement.center,
                            panOffset: canvasState.panOffset,
                            zoom: canvasState.zoom,
                            viewportSize: viewport
                        )
                        let isSelected = canvasState.selectedTileID == item.id

                        tileContent(item, placement, isSelected)
                            .frame(width: placement.width, height: placement.height)
                            .scaleEffect(canvasState.zoom)
                            .position(screenCenter)
                            .zIndex(Double(placement.zIndex))
                            .simultaneousGesture(
                                TapGesture().onEnded {
                                    canvasState.bringToFront(id: item.id)
                                }
                            )
                            .highPriorityGesture(
                                DragGesture(minimumDistance: 6)
                                    .onChanged { value in
                                        if activeTileDragStart[item.id] == nil {
                                            canvasState.bringToFront(id: item.id)
                                            activeTileDragStart[item.id] = CGPoint(x: placement.x, y: placement.y)
                                        }
                                        if let start = activeTileDragStart[item.id] {
                                            let z = SpatialCanvasMath.clampZoom(canvasState.zoom)
                                            var updated = placement
                                            updated.x = start.x + value.translation.width / z
                                            updated.y = start.y + value.translation.height / z
                                            canvasState.placements[item.id] = updated
                                        }
                                    }
                                    .onEnded { _ in
                                        activeTileDragStart.removeValue(forKey: item.id)
                                    }
                            )
                    }
                }

                // Transparent placed stickers synced on the Spatial Canvas layer
                ForEach(stickers) { sticker in
                    let worldCenter = CGPoint(
                        x: sticker.origin.x + sticker.size.width * 0.5,
                        y: sticker.origin.y + sticker.size.height * 0.5
                    )
                    let screenCenter = SpatialCanvasMath.canvasToScreen(
                        worldCenter,
                        panOffset: canvasState.panOffset,
                        zoom: canvasState.zoom,
                        viewportSize: viewport
                    )
                    TransparentStickerView(
                        sticker: sticker,
                        selected: selectedStickerID == sticker.id,
                        interactive: true,
                        onSelect: {
                            selectedStickerID = sticker.id
                            onSelectSticker?(sticker.id)
                        },
                        onMove: { nextOrigin in
                            onMoveSticker?(sticker.id, nextOrigin)
                        },
                        onResize: { nextSize in
                            onResizeSticker?(sticker.id, nextSize)
                        },
                        onDelete: {
                            if selectedStickerID == sticker.id { selectedStickerID = nil }
                            onDeleteSticker?(sticker.id)
                        }
                    )
                    .scaleEffect(canvasState.zoom)
                    .position(screenCenter)
                    .zIndex(500)
                }

                // Compact floating spatial HUD (bottom trailing) — zero clipped controls
                VStack {
                    Spacer(minLength: 0)
                    HStack(spacing: 8) {
                        spatialStatusPill
                        Spacer(minLength: 8)
                        spatialHudBar(viewport: viewport, showLabels: showLabels)
                    }
                    .padding(10)
                }
            }
            .clipped()
            .onAppear {
                canvasState.reconcile(tileIDs: items.map(\.id))
                if !didInitialFit && !items.isEmpty && viewport.width > 0 && viewport.height > 0 {
                    canvasState.fitAll(viewportSize: viewport)
                    didInitialFit = true
                }
            }
            .onChange(of: items.map(\.id)) { _, newIDs in
                canvasState.reconcile(tileIDs: newIDs)
            }
        }
    }

    private func spatialDotBackground(viewport: CGSize) -> some View {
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

    private var spatialStatusPill: some View {
        HStack(spacing: 5) {
            Image(systemName: "square.grid.2x2")
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(Theme.Palette.ink3)
            Text("\(items.count) \(items.count == 1 ? "tile" : "tiles")")
                .font(.system(size: 10.5, weight: .medium).monospacedDigit())
                .foregroundStyle(Theme.Palette.ink2)
                .fixedSize()
        }
        .padding(.horizontal, 8)
        .frame(height: 26)
        .background(
            RoundedRectangle(cornerRadius: Theme.Radius.button, style: .continuous)
                .fill(Theme.Palette.surface.opacity(0.92))
        )
        .overlay(
            RoundedRectangle(cornerRadius: Theme.Radius.button, style: .continuous)
                .strokeBorder(Theme.Palette.glassBorder, lineWidth: 0.5)
        )
    }

    private func spatialHudBar(viewport: CGSize, showLabels: Bool) -> some View {
        let zoomPct = Int((canvasState.zoom * 100).rounded())
        return HStack(spacing: 4) {
            hudButton(icon: "minus", label: nil, tooltip: "Zoom out") {
                withAnimation(Theme.Motion.snappy) {
                    canvasState.zoomBy(-SpatialCanvasMetrics.zoomStep, viewportSize: viewport)
                }
            }

            Button {
                withAnimation(Theme.Motion.snappy) {
                    canvasState.setZoomScale(1.0, viewportSize: viewport)
                }
            } label: {
                Text("\(zoomPct)%")
                    .font(.system(size: 10.5, weight: .semibold).monospacedDigit())
                    .foregroundStyle(Theme.Palette.ink)
                    .frame(minWidth: 38, minHeight: 22)
                    .fixedSize()
            }
            .buttonStyle(.plain)
            .xdiveTooltip("Reset zoom to 100%")

            hudButton(icon: "plus", label: nil, tooltip: "Zoom in") {
                withAnimation(Theme.Motion.snappy) {
                    canvasState.zoomBy(SpatialCanvasMetrics.zoomStep, viewportSize: viewport)
                }
            }

            Rectangle()
                .fill(Theme.Palette.hairline)
                .frame(width: 0.5, height: 14)
                .padding(.horizontal, 2)

            hudButton(
                icon: "arrow.up.left.and.arrow.down.right",
                label: showLabels ? "Fit" : nil,
                tooltip: "Fit all tiles in view"
            ) {
                withAnimation(Theme.Motion.snappy) {
                    canvasState.fitAll(viewportSize: viewport)
                }
            }

            hudButton(
                icon: "rectangle.3.group",
                label: showLabels ? "Arrange" : nil,
                tooltip: "Auto-arrange all tiles cleanly"
            ) {
                withAnimation(Theme.Motion.snappy) {
                    canvasState.autoArrange(tileIDs: items.map(\.id), viewportSize: viewport)
                }
            }

            let followTargetID = canvasState.selectedTileID ?? items.first?.id
            let isFollowing = canvasState.followActorID != nil
            hudButton(
                icon: isFollowing ? "location.fill" : "location",
                label: showLabels ? (isFollowing ? "Following" : "Follow") : nil,
                tooltip: isFollowing ? "Stop following actor cursor" : "Follow selected actor's cursor"
            ) {
                withAnimation(Theme.Motion.snappy) {
                    if isFollowing {
                        canvasState.setFollowActor(nil)
                    } else if let targetID = followTargetID {
                        canvasState.setFollowActor(targetID)
                        canvasState.centerOn(tileID: targetID, viewportSize: viewport)
                    }
                }
            }
        }
        .padding(.horizontal, 6)
        .frame(height: 28)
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
        Button(action: action) {
            HStack(spacing: 4) {
                Image(systemName: icon)
                    .font(.system(size: 10.5, weight: .semibold))
                if let label {
                    Text(label)
                        .font(.system(size: 10.5, weight: .medium))
                        .fixedSize()
                }
            }
            .foregroundStyle(Theme.Palette.ink2)
            .padding(.horizontal, label == nil ? 5 : 7)
            .frame(minWidth: 22, minHeight: 22)
            .background(
                RoundedRectangle(cornerRadius: Theme.Radius.chip, style: .continuous)
                    .fill(Theme.Palette.glassWell)
            )
        }
        .buttonStyle(.plain)
        .xdiveTooltip(tooltip, visibleTriggerLabel: label)
        .accessibilityLabel(tooltip)
    }
}
