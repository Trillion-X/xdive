#if os(iOS)
import SwiftUI
import UIKit
import UIKit.UIGestureRecognizerSubclass

/// A shared picture under the hand: a room's screen, or the person's own computer. Two fingers zoom, a double tap goes in and
/// out, and one finger moves it while it is large. While it is whole, a finger points; while the pen is out, it draws. Every
/// place it tells is in the picture itself: (0, 0) is its first corner, (1, 1) its last.
public struct RoomStage: UIViewRepresentable {
    public struct Hands {
        /// A tap that is not the first of two, when the picture answers taps with something that cannot be undone.
        public var waitsForSecondTap = false
        public var tap: (CGPoint) -> Void = { _ in }
        /// Where the finger points. nil: it was lifted.
        public var point: ((CGPoint?) -> Void)?
        /// A finished stroke and its width in the picture's own points. Answers whether somebody else draws it from now on.
        public var stroke: (([CGPoint], Double) async -> Bool)?
        /// Where the picture lies in the display, and how large it is.
        public var place: (CGRect, CGFloat) -> Void = { _, _ in }
        public var touched: (CGPoint?) -> Void = { _ in }
        public init() {}
    }

    let content: UIView
    let picture: CGSize?
    let isDrawing: Bool
    let colour: Color
    let name: String
    let hands: Hands
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    public init(content: UIView, picture: CGSize?, isDrawing: Bool = false, colour: Color, name: String, hands: Hands) {
        self.content = content
        self.picture = picture
        self.isDrawing = isDrawing
        self.colour = colour
        self.name = name
        self.hands = hands
    }

    public func makeUIView(context: Context) -> StageView { StageView(content: content) }

    public func updateUIView(_ view: StageView, context: Context) {
        view.hands = hands
        view.isStill = reduceMotion
        view.ink.colour = UIColor(colour)
        view.accessibilityLabel = name
        view.isDrawing = isDrawing
        view.picture = picture
    }

    public final class StageView: UIView, UIScrollViewDelegate, UIGestureRecognizerDelegate {
        private static let largest: CGFloat = 6
        private let scroll = UIScrollView()
        private let board = UIView()
        private let content: UIView
        let ink = InkView()
        private let finger = OneFinger()
        private let once = UITapGestureRecognizer()
        private let twice = UITapGestureRecognizer()
        var hands = Hands() { didSet { if hands.waitsForSecondTap != oldValue.waitsForSecondTap, hands.waitsForSecondTap { once.require(toFail: twice) } } }
        var isStill = false
        var isDrawing = false { didSet { if isDrawing != oldValue { settleFingers() } } }
        var picture: CGSize? { didSet { if picture != oldValue { setNeedsLayout() } } }
        private var laid = (bounds: CGSize.zero, picture: CGSize.zero)
        private var isPointing = false

        init(content: UIView) {
            self.content = content
            super.init(frame: .zero)
            backgroundColor = .clear
            scroll.delegate = self
            scroll.maximumZoomScale = Self.largest
            scroll.showsHorizontalScrollIndicator = false
            scroll.showsVerticalScrollIndicator = false
            scroll.contentInsetAdjustmentBehavior = .never
            scroll.delaysContentTouches = false
            scroll.decelerationRate = .fast
            scroll.alwaysBounceVertical = false
            scroll.alwaysBounceHorizontal = false
            scroll.scrollsToTop = false
            scroll.clipsToBounds = false
            addSubview(scroll)
            scroll.addSubview(board)
            board.addSubview(content)
            board.addSubview(ink)
            ink.isUserInteractionEnabled = false
            finger.addTarget(self, action: #selector(fingerMoved))
            once.addTarget(self, action: #selector(tapped))
            twice.addTarget(self, action: #selector(tappedTwice))
            twice.numberOfTapsRequired = 2
            for hand in [finger, once, twice] {
                hand.delegate = self
                hand.cancelsTouchesInView = false
                addGestureRecognizer(hand)
            }
            isAccessibilityElement = true
            accessibilityTraits = [.image, .allowsDirectInteraction]
            accessibilityCustomActions = [
                UIAccessibilityCustomAction(name: "Closer") { [weak self] _ in self?.go(to: 2.5, at: nil); return true },
                UIAccessibilityCustomAction(name: "Whole") { [weak self] _ in self?.go(to: 1, at: nil); return true },
            ]
            settleFingers()
        }

        @available(*, unavailable) required init?(coder: NSCoder) { fatalError("made in code") }

        /// The page's own buttons need the finger. Then the stage keeps out of its way.
        public override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
            content.isUserInteractionEnabled ? super.hitTest(point, with: event) : (bounds.contains(point) ? scroll : nil)
        }

        // MARK: Where the picture lies

        public override func layoutSubviews() {
            super.layoutSubviews()
            let shape = picture ?? bounds.size
            guard bounds.width > 0, bounds.size != laid.bounds || shape != laid.picture else { return }
            laid = (bounds.size, shape)
            scroll.minimumZoomScale = 1
            scroll.zoomScale = 1
            scroll.frame = bounds
            let by = min(bounds.width / shape.width, bounds.height / shape.height)
            board.frame = CGRect(x: 0, y: 0, width: shape.width * by, height: shape.height * by)
            for view in [content, ink] { view.frame = board.bounds }
            scroll.contentSize = board.frame.size
            settle()
            scroll.contentOffset = CGPoint(x: -scroll.contentInset.left, y: -scroll.contentInset.top)
            settleFingers()
        }

        private func settle() {
            let size = board.frame.size
            scroll.contentInset = UIEdgeInsets(top: max(0, (bounds.height - size.height) / 2), left: max(0, (bounds.width - size.width) / 2),
                                               bottom: max(0, (bounds.height - size.height) / 2), right: max(0, (bounds.width - size.width) / 2))
            tell()
        }

        private func tell() { hands.place(board.convert(board.bounds, to: self), scroll.zoomScale) }

        /// One finger moves a large picture. While the picture is whole, or the pen is out, one finger is for the picture.
        private func settleFingers() {
            scroll.panGestureRecognizer.minimumNumberOfTouches = isDrawing || scroll.zoomScale < 1.02 ? 2 : 1
        }

        public func viewForZooming(in scroll: UIScrollView) -> UIView? { board }
        public func scrollViewDidZoom(_ scroll: UIScrollView) { ink.zoom = scroll.zoomScale; settle() }
        public func scrollViewDidScroll(_ scroll: UIScrollView) { tell() }
        public func scrollViewDidEndZooming(_ scroll: UIScrollView, with view: UIView?, atScale scale: CGFloat) { settleFingers() }

        /// In to where the finger is, or out to the whole picture.
        private func go(to scale: CGFloat, at spot: CGPoint?) {
            let middle = spot ?? CGPoint(x: board.bounds.midX, y: board.bounds.midY)
            let size = CGSize(width: bounds.width / scale, height: bounds.height / scale)
            let move = {
                if scale <= 1 { self.scroll.setZoomScale(1, animated: false) }
                else { self.scroll.zoom(to: CGRect(x: middle.x - size.width / 2, y: middle.y - size.height / 2, width: size.width, height: size.height), animated: false) }
                self.scroll.layoutIfNeeded()
            }
            if isStill { move() } else {
                UIView.animate(springDuration: 0.42, bounce: 0.14, initialSpringVelocity: 0, delay: 0, options: [.allowUserInteraction, .beginFromCurrentState], animations: move)
            }
            settleFingers()
        }

        // MARK: Fingers

        public func gestureRecognizer(_ one: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool { true }

        private func spot(_ hand: UIGestureRecognizer) -> CGPoint { spot(hand.location(in: board)) }
        private func spot(_ point: CGPoint) -> CGPoint { CGPoint(x: point.x / max(1, board.bounds.width), y: point.y / max(1, board.bounds.height)) }
        private func isInside(_ spot: CGPoint) -> Bool { (0...1).contains(spot.x) && (0...1).contains(spot.y) }

        @objc private func tapped() {
            let spot = spot(once)
            if !isDrawing, isInside(spot) { hands.tap(spot) }
        }

        @objc private func tappedTwice() {
            guard !isDrawing else { return }
            let fill = bounds.height / max(1, board.bounds.height) * board.bounds.width > bounds.width * 1.05 ? bounds.height / max(1, board.bounds.height) : 2.5
            go(to: scroll.zoomScale > 1.05 ? 1 : min(Self.largest, max(2, fill)), at: twice.location(in: board))
        }

        @objc private func fingerMoved() {
            hands.touched(finger.state == .ended || finger.state == .cancelled ? nil : finger.location(in: nil))
            switch finger.state {
            case .began: if isDrawing { ink.begin(finger.location(in: board)) }
            case .changed:
                if isDrawing { ink.move(through: finger.passed.map { $0.preciseLocation(in: board) }) }
                else if scroll.zoomScale < 1.02, finger.hasMoved, let point = hands.point {
                    let spot = spot(finger)
                    if isInside(spot) { isPointing = true; point(spot) } else if isPointing { isPointing = false; point(nil) }
                }
            case .ended:
                if isDrawing { finishStroke() }
                // It rings under the finger at once, also while a second tap is waited for. Beside the picture it rings softly,
                // and is told to nobody.
                else if finger.isTap { ink.ring(at: finger.location(in: board), isLoud: isInside(spot(finger))) }
                if isPointing { isPointing = false; hands.point?(nil) }
            default:
                ink.drop()
                if isPointing { isPointing = false; hands.point?(nil) }
            }
        }

        private func finishStroke() {
            guard let stroke = ink.finish() else {
                let spot = spot(finger)
                ink.ring(at: finger.location(in: board), isLoud: isInside(spot))
                if isInside(spot) { hands.tap(spot) }
                return
            }
            let spots = stroke.points.map { spot($0) }, width = Double(stroke.line.lineWidth), hands = hands
            Task { @MainActor [ink] in
                let isTheirs = await hands.stroke?(spots, width) ?? false
                ink.leave(stroke.line, isTheirs: isTheirs)
            }
        }
    }
}

/// One finger, from the moment it is down. A second finger ends it: two are for zooming.
private final class OneFinger: UIGestureRecognizer {
    private weak var first: UITouch?
    private var start = CGPoint.zero
    private(set) var hasMoved = false
    private var began = 0.0
    var isTap: Bool { !hasMoved && CACurrentMediaTime() - began < 0.6 }
    /// Everywhere the finger was since the last picture.
    private(set) var passed: [UITouch] = []

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        guard first == nil, touches.count == 1, event.allTouches?.count == 1, let touch = touches.first else {
            if state == .began || state == .changed { state = .cancelled } else if first == nil { state = .failed }
            return
        }
        first = touch
        start = touch.location(in: view)
        hasMoved = false
        began = CACurrentMediaTime()
        passed = [touch]
        state = .began
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent) {
        guard let first, touches.contains(first) else { return }
        let now = first.location(in: view)
        if hypot(now.x - start.x, now.y - start.y) > 6 { hasMoved = true }
        passed = event.coalescedTouches(for: first) ?? [first]
        state = .changed
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) { if let first, touches.contains(first) { state = .ended } }
    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) { state = .cancelled }
    override func location(in view: UIView?) -> CGPoint { first?.location(in: view) ?? .zero }
    override func reset() { first = nil; passed = [] }
}

/// What this person draws, under the finger at once, and the rings where they tap.
final class InkView: UIView {
    var colour = UIColor.clear
    var zoom: CGFloat = 1
    private var points: [CGPoint] = []
    private var line: CAShapeLayer?
    struct Stroke { let points: [CGPoint]; let line: CAShapeLayer }

    func begin(_ point: CGPoint) {
        drop()
        points = [point]
        let line = CAShapeLayer()
        line.fillColor = nil
        line.strokeColor = colour.cgColor
        line.lineWidth = 4 / zoom
        line.lineCap = .round
        line.lineJoin = .round
        layer.addSublayer(line)
        self.line = line
    }

    func move(through passed: [CGPoint]) {
        guard let line, !points.isEmpty else { return }
        for point in passed where hypot(point.x - points[points.count - 1].x, point.y - points[points.count - 1].y) > 1 / zoom { points.append(point) }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        line.path = Self.path(points)
        CATransaction.commit()
    }

    /// The stroke, or nil when the finger only touched.
    func finish() -> Stroke? {
        defer { points = []; line = nil }
        guard let line, points.count > 2 else { line?.removeFromSuperlayer(); return nil }
        return Stroke(points: points, line: line)
    }

    func drop() {
        line?.removeFromSuperlayer()
        line = nil
        points = []
    }

    /// The page draws the same stroke now, so this one goes. Without a page it stays a while, and fades.
    func leave(_ line: CAShapeLayer, isTheirs: Bool) {
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = 1
        fade.toValue = 0
        fade.beginTime = CACurrentMediaTime() + (isTheirs ? 0.12 : 3)
        fade.duration = isTheirs ? 0.12 : 1.5
        fade.fillMode = .both
        fade.isRemovedOnCompletion = false
        CATransaction.begin()
        CATransaction.setCompletionBlock { line.removeFromSuperlayer() }
        line.add(fade, forKey: "leave")
        CATransaction.commit()
    }

    /// Two rings that run out from the finger, like a drop in water.
    func ring(at point: CGPoint, isLoud: Bool) {
        for (index, size) in [CGFloat(34), 58].enumerated() {
            let ring = CAShapeLayer()
            let radius = size / zoom
            ring.path = UIBezierPath(ovalIn: CGRect(x: -radius, y: -radius, width: radius * 2, height: radius * 2)).cgPath
            ring.position = point
            ring.fillColor = nil
            ring.strokeColor = colour.withAlphaComponent(isLoud ? 1 : 0.4).cgColor
            ring.lineWidth = 3 / zoom
            ring.opacity = 0
            layer.addSublayer(ring)
            let grow = CABasicAnimation(keyPath: "transform.scale"), fade = CABasicAnimation(keyPath: "opacity"), both = CAAnimationGroup()
            grow.fromValue = UIAccessibility.isReduceMotionEnabled ? 0.8 : 0.12
            grow.toValue = UIAccessibility.isReduceMotionEnabled ? 0.8 : 1
            fade.fromValue = index == 0 ? 0.95 : 0.5
            fade.toValue = 0
            both.animations = [grow, fade]
            both.duration = 0.6
            both.beginTime = CACurrentMediaTime() + Double(index) * 0.07
            both.timingFunction = CAMediaTimingFunction(controlPoints: 0.16, 1, 0.3, 1)
            CATransaction.begin()
            CATransaction.setCompletionBlock { ring.removeFromSuperlayer() }
            ring.add(both, forKey: "ring")
            CATransaction.commit()
        }
    }

    /// Bends through the middles between the points, so a quick finger leaves no corners.
    static func path(_ points: [CGPoint]) -> CGPath {
        let path = CGMutablePath()
        guard let first = points.first, let last = points.last else { return path }
        path.move(to: first)
        for index in 1..<max(1, points.count - 1) {
            let here = points[index], next = points[index + 1]
            path.addQuadCurve(to: CGPoint(x: (here.x + next.x) / 2, y: (here.y + next.y) / 2), control: here)
        }
        path.addLine(to: last)
        return path
    }
}
#endif
