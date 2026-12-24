import AppKit
import Combine
import SwiftUI

/// A friend's screen this person can point and draw on: the mouse over it is their cursor in the room, a drag draws a line,
/// and a right click takes their lines back. The mouse does nothing to the friend's Mac. The others' cursors and lines are on it too.
@MainActor
public final class RoomPointerView: NSView {
    private let show: (RoomVideoSender.Pointing) -> Void
    private let mayPoint: () -> Bool
    private var isInside = false
    private var line: [CGPoint] = []
    private var lines: [(id: String, points: [CGPoint])] = []
    private let ink = CAShapeLayer()
    private let inkView = NSView()
    private var othersInk: [CAShapeLayer] = []
    private var othersLines: [RoomOthers.Line] = []
    private var watching: AnyCancellable?

    public init(_ picture: NSView, others: RoomOthers? = nil, surfaceID: String = "", mayPoint: @escaping () -> Bool,
                show: @escaping (RoomVideoSender.Pointing) -> Void) {
        self.mayPoint = mayPoint
        self.show = show
        super.init(frame: .zero)
        var parts = [picture, inkView]
        if let others { parts.append(NSHostingView(rootView: OthersCursors(others: others, surfaceID: surfaceID))) }
        for view in parts {
            view.frame = bounds
            view.autoresizingMask = [.width, .height]
            addSubview(view)
        }
        inkView.wantsLayer = true
        inkView.layer?.addSublayer(ink)
        Self.pen(ink, NSColor(srgbRed: 1, green: 0.114, blue: 0.114, alpha: 1))
        watching = others?.$lines.sink { [weak self] lines in
            self?.othersLines = lines.filter { $0.surfaceID == surfaceID }
            self?.drawInk()
        }
        addTrackingArea(NSTrackingArea(
            rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeInActiveApp, .inVisibleRect], owner: self))
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("made in code only") }

    public override var isFlipped: Bool { true }
    public override func hitTest(_ point: NSPoint) -> NSView? { super.hitTest(point).map { _ in self } }
    public override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    public override func layout() {
        super.layout()
        drawInk()
    }

    public override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil { leave() }
    }

    // MARK: The mouse

    public override func mouseMoved(with event: NSEvent) { point(event) }
    public override func mouseEntered(with event: NSEvent) { point(event) }
    public override func mouseExited(with event: NSEvent) { if line.isEmpty { leave() } }

    public override func mouseDown(with event: NSEvent) {
        guard mayPoint() else { return }
        line = [place(event)]
        point(event)
    }

    public override func mouseDragged(with event: NSEvent) {
        guard let last = line.last else { return }
        let next = place(event)
        // A point every 2 points of the screen is as smooth as the eye sees, and keeps a long line small.
        if hypot((next.x - last.x) * bounds.width, (next.y - last.y) * bounds.height) >= 2 {
            line.append(next)
            drawInk()
        }
        point(event)
    }

    public override func mouseUp(with event: NSEvent) {
        if line.count > 1 {
            // Short, and never used twice: the host keeps only 24 letters of who and what.
            let id = String(UInt32.random(in: .min ... .max), radix: 36)
            lines.append((id, line))
            show(.drew(id: id, line))
        }
        line = []
        drawInk()
        if !bounds.contains(convert(event.locationInWindow, from: nil)) { leave() }
    }

    public override func menu(for event: NSEvent) -> NSMenu? {
        guard !lines.isEmpty else { return nil }
        let menu = NSMenu()
        menu.addItem(withTitle: "Clear my drawings", action: #selector(clearLines), keyEquivalent: "").target = self
        return menu
    }

    @objc func clearLines() {
        for line in lines { show(.tookBack(id: line.id)) }
        lines = []
        drawInk()
    }

    // MARK: Places

    /// 0 to 1 across the picture, Y down, never outside it.
    private func place(_ event: NSEvent) -> CGPoint {
        let at = convert(event.locationInWindow, from: nil)
        func part(_ value: CGFloat, of whole: CGFloat) -> CGFloat { whole > 0 ? min(1, max(0, value / whole)) : 0 }
        return CGPoint(x: part(at.x, of: bounds.width), y: part(at.y, of: bounds.height))
    }

    private var last = CGPoint.zero

    private func point(_ event: NSEvent) {
        // A small copy on the wall, or a picture behind something else, is only looked at.
        guard let content = window?.contentView, !line.isEmpty || content.hitTest(content.superview?.convert(event.locationInWindow, from: nil) ?? event.locationInWindow) === self else {
            return leave()
        }
        last = place(event)
        isInside = true
        show(.at(last))
    }

    private func leave() {
        guard isInside else { return }
        isInside = false
        show(.left(last))
    }

    private static func pen(_ layer: CAShapeLayer, _ colour: NSColor) {
        layer.fillColor = nil
        layer.strokeColor = colour.cgColor
        layer.lineWidth = 3
        layer.lineCap = .round
        layer.lineJoin = .round
    }

    private func drawInk() {
        func path(_ lines: [[CGPoint]]) -> CGPath {
            let path = CGMutablePath()
            for points in lines where points.count > 1 {
                path.addLines(between: points.map { CGPoint(x: $0.x * bounds.width, y: (1 - $0.y) * bounds.height) })
            }
            return path
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        ink.path = path(lines.map(\.points) + [line])
        othersInk.forEach { $0.removeFromSuperlayer() }
        othersInk = Dictionary(grouping: othersLines, by: \.colour).map { colour, lines in
            let layer = CAShapeLayer()
            Self.pen(layer, NSColor(hex: UInt32(colour.dropFirst(), radix: 16) ?? 0xFF1D1D))
            layer.path = path(lines.map(\.points))
            inkView.layer?.insertSublayer(layer, below: ink)
            return layer
        }
        CATransaction.commit()
    }
}

/// The others' cursors, the same ones as everywhere in xDive.
private struct OthersCursors: View {
    @ObservedObject var others: RoomOthers
    let surfaceID: String
    var body: some View { CursorsOnPicture(cursors: others.cursors, screen: others.place(of: surfaceID)) }
}
