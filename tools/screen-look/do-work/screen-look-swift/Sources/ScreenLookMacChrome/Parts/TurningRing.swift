// tools/screen-look/do-work/swift/Sources/ScreenLookMacChrome/Parts/TurningRing.swift
//
// PURPOSE
//   A ring whose colours run around for good: somebody is at it now. It is drawn once, and macOS turns the finished
//   picture, so the app does no work for it. A ring turned with repeatForever or a TimelineView makes its whole window lay
//   itself out on every frame, also while the window is closed (eight rings: 4.5 to 7 percent of a core; these: 0).
//
// NON-NEGOTIABLE INVARIANTS
//   1. The caller hands the colours, the width and the time of a turn. No state is named here.
//   2. Nothing in the app runs per frame.
//   3. A picture drawn without a window (ImageRenderer) can't hold an AppKit view: a still ring is drawn by the caller.

import AppKit
import SwiftUI

/// A ring whose colours run around for good, turned by macOS and not by the app.
public struct TurningRing: NSViewRepresentable {
    public struct Stop: Equatable {
        public var colour: Color
        public var at: Double
        public init(_ colour: Color, at: Double) { self.colour = colour; self.at = at }
    }

    /// The colours along the ring, clockwise from the right, each at its part of the whole circle.
    public var stops: [Stop]
    public var width: CGFloat
    /// How much of the circle is drawn, from its start, with round ends. 1 is a whole ring.
    public var arc: Double
    /// One turn, in seconds. Nil: it stands still.
    public var secondsATurn: Double?

    public init(stops: [Stop], width: CGFloat, arc: Double = 1, secondsATurn: Double?) {
        self.stops = stops
        self.width = width
        self.arc = arc
        self.secondsATurn = secondsATurn
    }

    public func makeNSView(context: Context) -> RingView { RingView() }
    public func updateNSView(_ view: RingView, context: Context) { view.show(self, in: context.environment) }
    public func sizeThatFits(_ proposal: ProposedViewSize, nsView: RingView, context: Context) -> CGSize? {
        proposal.replacingUnspecifiedDimensions()
    }

    public final class RingView: NSView {
        private let colours = CAGradientLayer()
        private let line = CAShapeLayer()
        private var ring: TurningRing?

        override init(frame: NSRect) {
            super.init(frame: frame)
            wantsLayer = true
            colours.type = .conic
            colours.startPoint = CGPoint(x: 0.5, y: 0.5)
            colours.endPoint = CGPoint(x: 1, y: 0.5)
            line.fillColor = nil
            line.strokeColor = .black
            line.lineCap = .round
            colours.mask = line
            layer?.addSublayer(colours)
        }

        @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

        /// The same way round as SwiftUI: down is down, and angles grow clockwise.
        public override var isFlipped: Bool { true }
        public override func hitTest(_ point: NSPoint) -> NSView? { nil }

        func show(_ ring: TurningRing, in environment: EnvironmentValues) {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            // The round end before the start of an arc belongs to its first colour, so that one comes back halfway round.
            var stops = ring.stops
            if ring.arc < 1, let first = stops.first, let last = stops.last {
                stops += [Stop(last.colour, at: (1 + last.at) / 2), Stop(first.colour, at: (1 + last.at) / 2)]
            }
            colours.colors = stops.map { $0.colour.resolve(in: environment).cgColor as Any }
            colours.locations = stops.map { NSNumber(value: $0.at) }
            CATransaction.commit()
            let turnChanged = self.ring?.secondsATurn != ring.secondsATurn
            self.ring = ring
            needsLayout = true
            if turnChanged { turn() }
        }

        public override func layout() {
            super.layout()
            guard let ring else { return }
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            colours.bounds = CGRect(origin: .zero, size: bounds.size)
            colours.position = CGPoint(x: bounds.midX, y: bounds.midY)
            line.frame = colours.bounds
            line.lineWidth = ring.width
            line.path = CGPath(ellipseIn: colours.bounds.insetBy(dx: ring.width / 2, dy: ring.width / 2), transform: nil)
            line.strokeEnd = ring.arc
            CATransaction.commit()
        }

        /// macOS drops a layer's animations when its view leaves the window, so they start again when it is back.
        public override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if window != nil { turn() }
        }

        public override func viewDidChangeBackingProperties() {
            super.viewDidChangeBackingProperties()
            let scale = window?.backingScaleFactor ?? 2
            colours.contentsScale = scale
            line.contentsScale = scale
        }

        private func turn() {
            colours.removeAnimation(forKey: "turn")
            guard let seconds = ring?.secondsATurn, seconds > 0 else { return }
            let turn = CABasicAnimation(keyPath: "transform.rotation.z")
            turn.fromValue = 0
            turn.toValue = 2 * Double.pi
            turn.duration = seconds
            turn.repeatCount = .infinity
            turn.isRemovedOnCompletion = false
            colours.add(turn, forKey: "turn")
        }
    }
}
