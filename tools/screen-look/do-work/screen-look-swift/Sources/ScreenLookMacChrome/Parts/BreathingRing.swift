// tools/screen-look/do-work/swift/Sources/ScreenLookMacChrome/Parts/BreathingRing.swift
//
// PURPOSE
//   A ring that grows and fades, and comes back, for good: somebody waits, works or speaks. Like TurningRing it is drawn
//   once and macOS moves the finished picture, so the app does no work for it.
//
// NON-NEGOTIABLE INVARIANTS
//   1. The caller hands the colour, both ends of a breath and its time. No state is named here.
//   2. Nothing in the app runs per frame.
//   3. Every ring with the same time breathes together, and a change on the way (a louder voice) keeps its place in the breath.
//   4. A picture drawn without a window (ImageRenderer) can't hold an AppKit view: a still ring is drawn by the caller.

import AppKit
import SwiftUI

/// A ring that breathes for good, moved by macOS and not by the app. It is drawn on its frame's edge and may reach past it.
public struct BreathingRing: NSViewRepresentable {
    public struct End: Equatable {
        public var scale: Double
        public var opacity: Double
        public init(scale: Double, opacity: Double) { self.scale = scale; self.opacity = opacity }
    }

    public var colour: Color
    public var width: CGFloat
    public var from: End
    public var to: End
    /// There and back, in seconds.
    public var secondsABreath: Double

    public init(_ colour: Color, width: CGFloat, from: End, to: End, secondsABreath: Double) {
        self.colour = colour
        self.width = width
        self.from = from
        self.to = to
        self.secondsABreath = secondsABreath
    }

    public func makeNSView(context: Context) -> RingView { RingView() }
    public func updateNSView(_ view: RingView, context: Context) { view.show(self, in: context.environment) }
    public func sizeThatFits(_ proposal: ProposedViewSize, nsView: RingView, context: Context) -> CGSize? {
        proposal.replacingUnspecifiedDimensions()
    }

    public final class RingView: NSView {
        private let line = CAShapeLayer()
        private var ring: BreathingRing?

        override init(frame: NSRect) {
            super.init(frame: frame)
            wantsLayer = true
            line.fillColor = nil
            layer?.addSublayer(line)
        }

        @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

        public override func hitTest(_ point: NSPoint) -> NSView? { nil }

        func show(_ ring: BreathingRing, in environment: EnvironmentValues) {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            line.strokeColor = ring.colour.resolve(in: environment).cgColor
            line.lineWidth = ring.width
            line.opacity = Float(ring.from.opacity)
            CATransaction.commit()
            let breathChanged = self.ring?.from != ring.from || self.ring?.to != ring.to || self.ring?.secondsABreath != ring.secondsABreath
            self.ring = ring
            if breathChanged { breathe() }
        }

        public override func layout() {
            super.layout()
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            line.bounds = CGRect(origin: .zero, size: bounds.size)
            line.position = CGPoint(x: bounds.midX, y: bounds.midY)
            line.path = CGPath(ellipseIn: line.bounds, transform: nil)
            CATransaction.commit()
        }

        /// macOS drops a layer's animations when its view leaves the window, so they start again when it is back.
        public override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if window != nil { breathe() }
        }

        public override func viewDidChangeBackingProperties() {
            super.viewDidChangeBackingProperties()
            line.contentsScale = window?.backingScaleFactor ?? 2
        }

        private func breathe() {
            line.removeAnimation(forKey: "breath")
            guard let ring, ring.secondsABreath > 0 else { return }
            let scale = CABasicAnimation(keyPath: "transform.scale")
            (scale.fromValue, scale.toValue) = (ring.from.scale, ring.to.scale)
            let opacity = CABasicAnimation(keyPath: "opacity")
            (opacity.fromValue, opacity.toValue) = (ring.from.opacity, ring.to.opacity)
            for half in [scale, opacity] {
                half.duration = ring.secondsABreath / 2
                half.autoreverses = true
                // Half a cosine: slow at both ends.
                half.timingFunction = CAMediaTimingFunction(controlPoints: 0.37, 0, 0.63, 1)
            }
            let breath = CAAnimationGroup()
            breath.animations = [scale, opacity]
            breath.duration = ring.secondsABreath
            breath.repeatCount = .infinity
            breath.isRemovedOnCompletion = false
            let now = line.convertTime(CACurrentMediaTime(), from: nil)
            breath.beginTime = now - now.truncatingRemainder(dividingBy: ring.secondsABreath)
            line.add(breath, forKey: "breath")
        }
    }
}
