// Lightweight click-through Bézier trail overlay (soft fading wake dots or tapered ribbon).
// Ordered in ONLY while trail particles are alive (~0.36 s), then ordered out with zero idle CPU.
// Automatically suppressed when macOS Reduce Motion is enabled.
import AppKit
import QuartzCore

@MainActor
final class CursorTrailOverlay {
    struct Sample {
        let actorId: String
        let screenPoint: NSPoint
        let createdAt: CFTimeInterval
        let color: NSColor
        let radius: CGFloat
        let style: CursorTrailStyle
    }

    private let panel: TrailPanel
    private let trailView: TrailCanvasView
    private var samples: [Sample] = []
    private var timer: DispatchSourceTimer?
    private let sampleLifetime: CFTimeInterval = 0.36
    private let maxSamplesPerActor: Int = 28

    init() {
        let bounds = Self.unionScreenFrame()
        let view = TrailCanvasView(frame: NSRect(origin: .zero, size: bounds.size))
        self.trailView = view
        let panel = TrailPanel(
            contentRect: bounds,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.level = .statusBar
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = false
        panel.hidesOnDeactivate = false
        panel.ignoresMouseEvents = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        panel.contentView = view
        self.panel = panel
    }

    func emit(actorId: String, point: NSPoint, color: NSColor, scale: Double, style: CursorTrailStyle) {
        guard style != .none else { return }
        guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }

        let now = CACurrentMediaTime()
        // Avoid clustering duplicate points closer than 5pt for dots (or 2.5pt for ribbon)
        let minStep: CGFloat = style == .ribbon ? 2.5 : 6.0
        if let last = samples.last(where: { $0.actorId == actorId }) {
            if hypot(point.x - last.screenPoint.x, point.y - last.screenPoint.y) < minStep {
                return
            }
        }

        let radius = CGFloat(min(max(scale, 0.6), 2.5)) * (style == .ribbon ? 3.2 : 3.6)
        samples.append(Sample(
            actorId: actorId,
            screenPoint: point,
            createdAt: now,
            color: color,
            radius: radius,
            style: style
        ))

        // Cap samples per actor
        var count = 0
        samples = samples.reversed().filter { s in
            if s.actorId != actorId { return true }
            count += 1
            return count <= maxSamplesPerActor
        }.reversed()

        syncPanelFrame()
        if !panel.isVisible {
            panel.orderFrontRegardless()
        }
        startTimerIfNeeded()
        redraw(at: now)
    }

    func clear(actorId: String) {
        samples.removeAll { $0.actorId == actorId }
        if samples.isEmpty {
            stopAndHide()
        } else {
            redraw(at: CACurrentMediaTime())
        }
    }

    func clearAll() {
        samples.removeAll()
        stopAndHide()
    }

    private func syncPanelFrame() {
        let union = Self.unionScreenFrame()
        if panel.frame != union {
            panel.setFrame(union, display: false)
            trailView.frame = NSRect(origin: .zero, size: union.size)
        }
        trailView.screenOrigin = union.origin
    }

    private static func unionScreenFrame() -> NSRect {
        let screens = NSScreen.screens
        guard let first = screens.first else {
            return NSRect(x: 0, y: 0, width: 1440, height: 900)
        }
        return screens.dropFirst().reduce(first.frame) { $0.union($1.frame) }
    }

    private func startTimerIfNeeded() {
        guard timer == nil else { return }
        let src = DispatchSource.makeTimerSource(queue: .main)
        src.schedule(deadline: .now() + .milliseconds(16), repeating: .milliseconds(16), leeway: .milliseconds(2))
        src.setEventHandler { [weak self] in
            MainActor.assumeIsolated {
                self?.tick()
            }
        }
        src.resume()
        timer = src
    }

    private func tick() {
        let now = CACurrentMediaTime()
        samples.removeAll { (now - $0.createdAt) >= sampleLifetime }
        if samples.isEmpty {
            stopAndHide()
            return
        }
        redraw(at: now)
    }

    private func redraw(at now: CFTimeInterval) {
        trailView.renderData = TrailCanvasView.RenderData(
            samples: samples,
            now: now,
            lifetime: sampleLifetime
        )
        trailView.needsDisplay = true
    }

    private func stopAndHide() {
        timer?.cancel()
        timer = nil
        trailView.renderData = nil
        trailView.needsDisplay = true
        if panel.isVisible {
            panel.orderOut(nil)
        }
    }
}

private final class TrailPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

private final class TrailCanvasView: NSView {
    struct RenderData {
        let samples: [CursorTrailOverlay.Sample]
        let now: CFTimeInterval
        let lifetime: CFTimeInterval
    }

    var screenOrigin: NSPoint = .zero
    var renderData: RenderData?

    override var isOpaque: Bool { false }

    override func draw(_ dirtyRect: NSRect) {
        guard let data = renderData, !data.samples.isEmpty, let ctx = NSGraphicsContext.current?.cgContext else {
            return
        }
        ctx.saveGState()

        // Group samples by actor while preserving chronological order
        var byActor: [String: [CursorTrailOverlay.Sample]] = [:]
        var actorOrder: [String] = []
        for s in data.samples {
            if byActor[s.actorId] == nil {
                actorOrder.append(s.actorId)
            }
            byActor[s.actorId, default: []].append(s)
        }

        for actorId in actorOrder {
            guard let list = byActor[actorId], !list.isEmpty else { continue }
            let style = list.last?.style ?? .dots
            switch style.rawValue {
            case "none":
                continue
            case "dots":
                for sample in list {
                    let age = (data.now - sample.createdAt) / data.lifetime
                    guard age >= 0, age < 1 else { continue }
                    let life = CGFloat(1.0 - age)
                    let eased = life * life
                    let lx = sample.screenPoint.x - screenOrigin.x
                    let ly = sample.screenPoint.y - screenOrigin.y

                    // Outer soft halo
                    let haloR = sample.radius * (1.2 + 0.9 * eased)
                    ctx.setFillColor(sample.color.withAlphaComponent(0.22 * eased).cgColor)
                    ctx.fillEllipse(in: CGRect(x: lx - haloR, y: ly - haloR, width: haloR * 2, height: haloR * 2))

                    // Crisp inner core dot
                    let coreR = max(1.1, sample.radius * 0.72 * eased)
                    ctx.setFillColor(sample.color.withAlphaComponent(0.62 * eased).cgColor)
                    ctx.fillEllipse(in: CGRect(x: lx - coreR, y: ly - coreR, width: coreR * 2, height: coreR * 2))
                }
            case "ribbon":
                guard list.count >= 2 else { continue }
                ctx.setLineCap(.round)
                ctx.setLineJoin(.round)
                for i in 1..<list.count {
                    let prev = list[i - 1]
                    let curr = list[i]
                    let age = (data.now - curr.createdAt) / data.lifetime
                    guard age >= 0, age < 1 else { continue }
                    let life = CGFloat(1.0 - age)
                    let eased = life * life
                    let pA = CGPoint(x: prev.screenPoint.x - screenOrigin.x, y: prev.screenPoint.y - screenOrigin.y)
                    let pB = CGPoint(x: curr.screenPoint.x - screenOrigin.x, y: curr.screenPoint.y - screenOrigin.y)

                    // Outer soft glow ribbon
                    ctx.setStrokeColor(curr.color.withAlphaComponent(0.20 * eased).cgColor)
                    ctx.setLineWidth(max(1.5, curr.radius * 2.4 * eased))
                    ctx.beginPath()
                    ctx.move(to: pA)
                    ctx.addLine(to: pB)
                    ctx.strokePath()

                    // Bright inner ribbon core
                    ctx.setStrokeColor(curr.color.withAlphaComponent(0.58 * eased).cgColor)
                    ctx.setLineWidth(max(1.0, curr.radius * 1.15 * eased))
                    ctx.beginPath()
                    ctx.move(to: pA)
                    ctx.addLine(to: pB)
                    ctx.strokePath()
                }
            default:
                continue
            }
        }

        ctx.restoreGState()
    }
}
