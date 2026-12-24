import SwiftUI

/// Fades the top and bottom of a scroll view's content into clear, as it scrolls past them. Rows: `surface.scrollFade`.
/// The static progress values are for pictures and proofs; a live view passes none.
public struct ChatStreamScrollFadeModifier: ViewModifier {
    public var staticTopProgress: Double?
    public var staticBottomProgress: Double?

    @Environment(\.macLook) private var look
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var dynamicProgress = ScrollEdgeProgress()

    public init(staticTopProgress: Double? = nil, staticBottomProgress: Double? = nil) {
        self.staticTopProgress = staticTopProgress
        self.staticBottomProgress = staticBottomProgress
    }

    private var activeTop: Double {
        min(1.0, max(0.0, staticTopProgress ?? dynamicProgress.top))
    }

    private var activeBottom: Double {
        min(1.0, max(0.0, staticBottomProgress ?? dynamicProgress.bottom))
    }

    @ViewBuilder
    private func applySoftScrollEdge<V: View>(_ view: V) -> some View {
        if #available(macOS 26.0, *) {
            view.scrollEdgeEffectStyle(.soft, for: [.top, .bottom])
        } else {
            view
        }
    }

    @ViewBuilder
    private func applyScrollGeometryTracking<V: View>(_ view: V, rows: SurfaceLook.ScrollFade) -> some View {
        if staticTopProgress != nil || staticBottomProgress != nil {
            view
        } else if #available(macOS 15.0, *) {
            view.onScrollGeometryChange(for: ScrollEdgeProgress.self) { geo in
                let raw = rows.edgeProgress(
                    contentOffsetY: Double(geo.contentOffset.y),
                    topInset: Double(geo.contentInsets.top),
                    contentHeight: Double(geo.contentSize.height),
                    viewportHeight: Double(geo.containerSize.height)
                )
                return ScrollEdgeProgress(
                    top: (raw.top * rows.steps).rounded() / rows.steps,
                    bottom: (raw.bottom * rows.steps).rounded() / rows.steps
                )
            } action: { _, next in
                guard abs(dynamicProgress.top - next.top) > 0.01
                    || abs(dynamicProgress.bottom - next.bottom) > 0.01 else { return }
                withAnimation(rows.progressMotion.animation(reduceMotion: reduceMotion, reducedSeconds: look.rows(MotionRows.self).reducedSeconds)) {
                    dynamicProgress = next
                }
            }
        } else {
            view
        }
    }

    public func body(content: Content) -> some View {
        let rows = look.rows(SurfaceLook.self).scrollFade
        let top = activeTop
        let bottom = activeBottom

        applyScrollGeometryTracking(applySoftScrollEdge(content), rows: rows)
            .mask {
                VStack(spacing: 0) {
                    LinearGradient(
                        stops: rows.topStops.map { .init(color: Color.black.opacity(1.0 - $0.value * top), location: $0.location) },
                        startPoint: .top,
                        endPoint: .bottom
                    )
                    .frame(height: CGFloat(rows.topHeight))

                    Color.black

                    LinearGradient(
                        stops: rows.bottomStops.map { .init(color: Color.black.opacity(1.0 - $0.value * bottom), location: $0.location) },
                        startPoint: .top,
                        endPoint: .bottom
                    )
                    .frame(height: CGFloat(rows.bottomHeight))
                }
            }
    }
}

/// A translucent wash behind the floating top or bottom bar of a panel, fading to clear. Rows: `surface.edgeFeather`.
/// A stop of 0 is clear, so the wash ends without a visible edge.
public struct EdgeFeatherBackdrop: View {
    public enum Edge { case top, bottom }
    public var edge: Edge

    @Environment(\.macLook) private var look
    @Environment(\.colorScheme) private var scheme

    public init(edge: Edge) {
        self.edge = edge
    }

    public var body: some View {
        let rows = look.rows(SurfaceLook.self).edgeFeather
        let colour = look.colour(rows.colour, scheme: scheme)
        let stops = (edge == .top ? rows.topStops : rows.bottomStops).map {
            Gradient.Stop(color: $0.value == 0 ? Color.clear : colour.opacity($0.value), location: $0.location)
        }
        LinearGradient(stops: stops, startPoint: .top, endPoint: .bottom)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }
}

/// The top edge of a settings pane: a material and a surface tint that fade in as the pane scrolls.
/// `surface` is the pane's window colour; the app passes it. Rows: `surface.topScrim`.
public struct TopScrollScrim: View {
    public var progress: Double
    public var surface: Color

    @Environment(\.macLook) private var look

    public init(progress: Double, surface: Color) {
        self.progress = progress
        self.surface = surface
    }

    public var body: some View {
        let rows = look.rows(SurfaceLook.self).topScrim
        let clamped = min(1.0, max(0.0, progress))
        let alphaMask = LinearGradient(
            stops: rows.materialStops.map { Gradient.Stop(color: Color.black.opacity($0.value), location: CGFloat($0.location)) },
            startPoint: .top,
            endPoint: .bottom
        )
        let tint = LinearGradient(
            stops: rows.tintStops.map { Gradient.Stop(color: surface.opacity($0.value), location: CGFloat($0.location)) },
            startPoint: .top,
            endPoint: .bottom
        )
        ZStack {
            Rectangle().fill(.ultraThinMaterial).mask(alphaMask)
            tint
        }
        .frame(maxWidth: .infinity)
        .frame(height: CGFloat(rows.height))
        .opacity(clamped)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}
