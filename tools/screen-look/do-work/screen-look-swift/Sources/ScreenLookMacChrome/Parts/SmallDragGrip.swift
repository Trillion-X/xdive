import SwiftUI

/// A grip of dots that moves its panel. It reports the drag in three steps and is faint until it is hovered or shown.
/// Give it a `.help` text at the call site; the words are not in the part.
public struct DragGrip: View {
    public var isVisible: Bool
    public var onDragBegan: () -> Void
    public var onDragMoved: () -> Void
    public var onDragEnded: () -> Void

    @State private var activeDrag = false
    @Environment(\.macLook) private var look
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    public init(
        isVisible: Bool,
        onDragBegan: @escaping () -> Void,
        onDragMoved: @escaping () -> Void,
        onDragEnded: @escaping () -> Void
    ) {
        self.isVisible = isVisible
        self.onDragBegan = onDragBegan
        self.onDragMoved = onDragMoved
        self.onDragEnded = onDragEnded
    }

    public var body: some View {
        let rows = look.rows(SmallLook.self).dragGrip
        let dot = look.colour(rows.dot, scheme: scheme)
        VStack(spacing: CGFloat(rows.dotSpacing)) {
            ForEach(0..<rows.rows, id: \.self) { _ in
                HStack(spacing: CGFloat(rows.dotSpacing)) {
                    ForEach(0..<rows.columns, id: \.self) { _ in
                        Circle().fill(dot).frame(width: CGFloat(rows.dotSize), height: CGFloat(rows.dotSize))
                    }
                }
            }
        }
        .frame(width: CGFloat(rows.width), height: CGFloat(rows.height))
        .contentShape(Rectangle())
        .opacity(activeDrag ? rows.opacity.dragging : (isVisible ? rows.opacity.visible : rows.opacity.hidden))
        .animation(
            rows.visibilityMotion.animation(reduceMotion: reduceMotion, reducedSeconds: look.rows(MotionRows.self).reducedSeconds),
            value: isVisible
        )
        .gesture(
            DragGesture(minimumDistance: CGFloat(rows.minimumDistance))
                .onChanged { _ in
                    if !activeDrag {
                        activeDrag = true
                        onDragBegan()
                    }
                    onDragMoved()
                }
                .onEnded { _ in
                    activeDrag = false
                    onDragEnded()
                }
        )
    }
}
