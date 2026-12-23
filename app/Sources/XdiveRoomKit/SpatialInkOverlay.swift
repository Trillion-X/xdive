import SwiftUI

/// Normalized `[0..1, 0..1]` multi-peer live spatial ink and 600 ms tap-to-ping laser ring overlay.
/// Strokes fade gently after `ephemeralSeconds` (4.5 s default) unless pinned.
public struct SpatialInkOverlay: View {
    @Environment(\.xdiveLook) private var look

    public var strokes: [SpatialStroke]
    public var pings: [PointPing]
    public var isDrawingEnabled: Bool
    public var isPinned: Bool
    public var localActorID: String
    public var activeSurfaceID: String?
    public var activeColorCSS: String?
    public var ephemeralSeconds: Double
    public var onCommitStroke: (SpatialStroke) -> Void
    public var onPing: (PointPing) -> Void

    @ViewState private var draftPoints: [SpatialPoint] = []

    public init(
        strokes: [SpatialStroke],
        pings: [PointPing],
        isDrawingEnabled: Bool,
        isPinned: Bool = false,
        localActorID: String,
        activeSurfaceID: String? = nil,
        activeColorCSS: String? = nil,
        ephemeralSeconds: Double = 4.5,
        onCommitStroke: @escaping (SpatialStroke) -> Void,
        onPing: @escaping (PointPing) -> Void
    ) {
        self.strokes = strokes
        self.pings = pings
        self.isDrawingEnabled = isDrawingEnabled
        self.isPinned = isPinned
        self.localActorID = localActorID
        self.activeSurfaceID = activeSurfaceID
        self.activeColorCSS = activeColorCSS
        self.ephemeralSeconds = ephemeralSeconds
        self.onCommitStroke = onCommitStroke
        self.onPing = onPing
    }

    public var body: some View {
        GeometryReader { proxy in
            let size = proxy.size
            TimelineView(.animation(minimumInterval: 1.0 / 30.0, paused: strokes.isEmpty && pings.isEmpty && draftPoints.isEmpty)) { context in
                let nowMs = context.date.timeIntervalSince1970 * 1000.0
                Canvas { graphics, canvasSize in
                    drawCommittedStrokes(graphics: &graphics, size: canvasSize, nowMs: nowMs)
                    drawDraftStroke(graphics: &graphics, size: canvasSize)
                    drawPings(graphics: &graphics, size: canvasSize, nowMs: nowMs)
                }
            }
            .contentShape(Rectangle())
            .gesture(drawGesture(size: size), including: isDrawingEnabled ? .all : .none)
            .simultaneousGesture(pingGesture(size: size), including: isDrawingEnabled ? .none : .all)
        }
    }

    private func drawCommittedStrokes(graphics: inout GraphicsContext, size: CGSize, nowMs: Double) {
        let ttlMs = ephemeralSeconds * 1000.0
        for stroke in strokes where stroke.points.count >= 2 {
            let ageMs = max(0, nowMs - Double(stroke.createdAtMs))
            let opacity: Double
            if stroke.pinned {
                opacity = 0.92
            } else if ageMs >= ttlMs {
                continue
            } else if ageMs > ttlMs * 0.65 {
                let fade = (ageMs - ttlMs * 0.65) / (ttlMs * 0.35)
                opacity = max(0, 0.92 * (1.0 - fade))
            } else {
                opacity = 0.92
            }

            let path = smoothedPath(points: stroke.points, size: size)
            let color = look.color(fromCSS: stroke.colorCSS).opacity(opacity)
            let width = CGFloat(stroke.lineWidthNorm) * min(size.width, size.height)
            graphics.stroke(
                path,
                with: .color(color),
                style: StrokeStyle(lineWidth: max(2.2, width), lineCap: .round, lineJoin: .round)
            )
        }
    }

    private func drawDraftStroke(graphics: inout GraphicsContext, size: CGSize) {
        guard draftPoints.count >= 2 else { return }
        let path = smoothedPath(points: draftPoints, size: size)
        let color = activeColorCSS.map { look.color(fromCSS: $0) } ?? look.brandAccentColor
        graphics.stroke(
            path,
            with: .color(color),
            style: StrokeStyle(lineWidth: 3.4, lineCap: .round, lineJoin: .round)
        )
    }

    private func drawPings(graphics: inout GraphicsContext, size: CGSize, nowMs: Double) {
        let pingDurationMs = 600.0
        for ping in pings {
            let age = max(0, nowMs - Double(ping.createdAtMs))
            guard age < pingDurationMs else { continue }
            let progress = age / pingDurationMs
            let center = CGPoint(x: CGFloat(ping.point.x) * size.width, y: CGFloat(ping.point.y) * size.height)
            let radius = CGFloat(8.0 + progress * 34.0)
            let color = look.color(fromCSS: ping.colorCSS).opacity(1.0 - progress)
            graphics.stroke(
                Path(ellipseIn: CGRect(x: center.x - radius, y: center.y - radius, width: radius * 2, height: radius * 2)),
                with: .color(color),
                lineWidth: CGFloat(max(1.0, 2.8 * (1.0 - progress)))
            )
            let dotR: CGFloat = 4.0
            graphics.fill(
                Path(ellipseIn: CGRect(x: center.x - dotR, y: center.y - dotR, width: dotR * 2, height: dotR * 2)),
                with: .color(color)
            )
        }
    }

    private func smoothedPath(points: [SpatialPoint], size: CGSize) -> Path {
        var path = Path()
        guard let first = points.first else { return path }
        let denorm: (SpatialPoint) -> CGPoint = { pt in
            CGPoint(x: CGFloat(pt.x) * size.width, y: CGFloat(pt.y) * size.height)
        }
        path.move(to: denorm(first))
        if points.count == 2 {
            path.addLine(to: denorm(points[1]))
            return path
        }
        for i in 1..<(points.count - 1) {
            let curr = denorm(points[i])
            let next = denorm(points[i + 1])
            let mid = CGPoint(x: (curr.x + next.x) * 0.5, y: (curr.y + next.y) * 0.5)
            path.addQuadCurve(to: mid, control: curr)
        }
        if let last = points.last {
            path.addLine(to: denorm(last))
        }
        return path
    }

    private func drawGesture(size: CGSize) -> some Gesture {
        DragGesture(minimumDistance: 0)
            .onChanged { value in
                let nx = Double(value.location.x / max(size.width, 1))
                let ny = Double(value.location.y / max(size.height, 1))
                draftPoints.append(SpatialPoint(x: nx, y: ny))
            }
            .onEnded { _ in
                if draftPoints.count >= 2 {
                    let stroke = SpatialStroke(
                        actorID: localActorID,
                        surfaceID: activeSurfaceID,
                        colorCSS: activeColorCSS,
                        points: draftPoints,
                        pinned: isPinned
                    )
                    onCommitStroke(stroke)
                } else if let pt = draftPoints.first {
                    let ping = PointPing(
                        actorID: localActorID,
                        surfaceID: activeSurfaceID,
                        point: pt,
                        colorCSS: activeColorCSS
                    )
                    onPing(ping)
                }
                draftPoints.removeAll()
            }
    }

    private func pingGesture(size: CGSize) -> some Gesture {
        SpatialTapGesture()
            .onEnded { value in
                let nx = Double(value.location.x / max(size.width, 1))
                let ny = Double(value.location.y / max(size.height, 1))
                let ping = PointPing(
                    actorID: localActorID,
                    surfaceID: activeSurfaceID,
                    point: SpatialPoint(x: nx, y: ny),
                    colorCSS: activeColorCSS
                )
                onPing(ping)
            }
    }
}
