import ScreenLookMacChrome
import SwiftUI

/// The marks on one screen, drawn under the cursors. Ink stays click-through; hovering a mark shows a one-click dismiss pill.
struct LiveMarksView: View {
    @ObservedObject var marks: LiveMarks
    /// This screen, in the points all screens share.
    let screen: CGRect
    /// It is the screen's picture in the room, not the screen itself.
    var isPicture = false

    var body: some View {
        ZStack(alignment: .topLeading) {
            Color.clear.allowsHitTesting(false)
            ForEach(marks.shown.filter { $0.reach.intersects(screen) && (isPicture || marks.away != screen) }) { mark in
                LiveMarkView(
                    mark: mark,
                    screen: screen,
                    showDismiss: !isPicture && marks.hoveredMarkID == mark.id,
                    dismissRect: marks.dismissButtonRect(for: mark),
                    onDismiss: { marks.dismiss(mark.id) }
                )
            }
        }
    }
}

/// One mark at its place on this screen: its ink, its number at the corner of its thing, and its words beside it.
private struct LiveMarkView: View {
    @ObservedObject var mark: LiveMark
    let screen: CGRect
    let showDismiss: Bool
    let dismissRect: CGRect
    let onDismiss: () -> Void

    @Environment(\.macLook) private var look

    var body: some View {
        let colour = look.cursorColour(mark.colour)
        let step = look.rows(MarkLook.self).step
        let reach = mark.reach
        ZStack(alignment: .topLeading) {
            MarkInk(mark.shape.moved(by: CGPoint(x: -screen.minX, y: -screen.minY)), colour: colour, drawn: mark.drawn)
                .allowsHitTesting(false)
            if let number = mark.number {
                MarkStep(number, colour: colour)
                    .offset(x: mark.thing.minX - screen.minX - CGFloat(step.size) / 2, y: mark.thing.minY - screen.minY - CGFloat(step.size) / 2)
                    .allowsHitTesting(false)
            }
            if let text = mark.text, let at = mark.labelAt {
                MarkLabel(text, colour: colour)
                    .offset(x: at.x - screen.minX, y: at.y - screen.minY)
                    .allowsHitTesting(false)
            }
            Color.clear
                .frame(width: reach.width, height: reach.height)
                .offset(x: reach.minX - screen.minX, y: reach.minY - screen.minY)
                .allowsHitTesting(false)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("\(mark.name): \(mark.says)")
            if showDismiss {
                Button(action: onDismiss) {
                    Image(systemName: "xmark")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(.white)
                        .frame(width: dismissRect.width, height: dismissRect.height)
                        .background(Circle().fill(Color.black.opacity(0.72)))
                        .overlay(Circle().stroke(Color.white.opacity(0.28), lineWidth: 0.75))
                        .shadow(color: .black.opacity(0.32), radius: 3, y: 1)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Dismiss \(mark.name)'s drawing")
                .offset(x: dismissRect.minX - screen.minX, y: dismissRect.minY - screen.minY)
            }
        }
        .opacity(mark.opacity)
        .frame(width: screen.width, height: screen.height, alignment: .topLeading)
    }
}
