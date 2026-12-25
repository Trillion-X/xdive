import ScreenLookMacChrome
import SwiftUI

/// The marks on one screen, drawn under the cursors. Nothing here takes a click.
struct LiveMarksView: View {
    @ObservedObject var marks: LiveMarks
    /// This screen, in the points all screens share.
    let screen: CGRect
    /// It is the screen's picture in the room, not the screen itself.
    var isPicture = false

    var body: some View {
        ZStack(alignment: .topLeading) {
            Color.clear
            ForEach(marks.shown.filter { $0.reach.intersects(screen) && (isPicture || marks.away != screen) }) { mark in
                LiveMarkView(mark: mark, screen: screen)
            }
        }
        .allowsHitTesting(false)
    }
}

/// One mark at its place on this screen: its ink, its number at the corner of its thing, and its words beside it.
private struct LiveMarkView: View {
    @ObservedObject var mark: LiveMark
    let screen: CGRect

    @Environment(\.macLook) private var look

    var body: some View {
        let colour = look.cursorColour(mark.colour)
        let step = look.rows(MarkLook.self).step
        let reach = mark.reach
        ZStack(alignment: .topLeading) {
            MarkInk(mark.shape.moved(by: CGPoint(x: -screen.minX, y: -screen.minY)), colour: colour, drawn: mark.drawn)
            if let number = mark.number {
                MarkStep(number, colour: colour)
                    .offset(x: mark.thing.minX - screen.minX - CGFloat(step.size) / 2, y: mark.thing.minY - screen.minY - CGFloat(step.size) / 2)
            }
            if let text = mark.text, let at = mark.labelAt {
                MarkLabel(text, colour: colour)
                    .offset(x: at.x - screen.minX, y: at.y - screen.minY)
            }
            Color.clear
                .frame(width: reach.width, height: reach.height)
                .offset(x: reach.minX - screen.minX, y: reach.minY - screen.minY)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("\(mark.name): \(mark.says)")
        }
        .opacity(mark.opacity)
        .frame(width: screen.width, height: screen.height, alignment: .topLeading)
    }
}
