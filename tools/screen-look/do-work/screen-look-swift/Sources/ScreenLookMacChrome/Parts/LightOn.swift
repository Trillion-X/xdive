import AppKit
import CoreImage
import QuartzCore
import SwiftUI

// Light on one thing, while everything else on the screen goes dark and soft. The light has the shape of the thing itself, so nothing
// beside it is bright and nothing of it is dark, and it fades out softly. It glides to the next thing and takes its shape on the way.
//
//   var light = LightOnMotion(look, isCalm: reduceMotion)
//   light.go(to: [LitThing(window.frame, corner: 16)], by: seconds)   // once a frame. []: dark, and nothing lit. Nil: it is day.
//   view.show(light.now, in: screen)                                  // a LightOnView over the whole screen
//
// A place without a clock of its own uses the view for SwiftUI: LightOn([LitThing(frame)]).

/// The rows of the light, the same ones the web reads: `read-data/mac-look/light-on.json`.
public struct LightOnLook: LookRows {
    public static var key: String { "light-on" }

    public struct Stop: Codable, Sendable { public var location, value: Double }
    /// macOS blurs what lies behind a window with a material that is a little dark of its own; `dark` lies over that.
    public struct Mac: Codable, Sendable { public var dark: LookColour }

    public var dark: LookColour
    public var blur, edge: Double
    public var stops: [Stop]
    /// Where it is this dark, nothing is sharp any more. What lies beside the thing gets soft sooner than dark: a window's edge that stayed
    /// sharp there would look like a line somebody forgot.
    public var soft: Double
    public var around, corner: Double
    public var glide, arrive, leave: AnimationLook
    public var mac: Mac

    /// The way the light goes to the next thing, for what goes with it.
    public var glides: Animation { .spring(glide.goes) }

    /// How dark it is this far from what is lit: 0 at its edge, 1 from `edge` points on.
    public func fall(_ distance: Double) -> Double {
        let part = distance / edge
        guard let next = stops.firstIndex(where: { $0.location >= part }) else { return 1 }
        guard next > 0 else { return stops[0].value }
        let (from, to) = (stops[next - 1], stops[next])
        return from.value + (to.value - from.value) * (part - from.location) / (to.location - from.location)
    }

    /// The softness brings `soft` of the dark along, the shade over it the rest: together they are as dark as it is to be.
    func soft(at dark: Double) -> Double { min(dark / soft, 1) }
    func shade(at dark: Double) -> Double { max((dark - soft) / (1 - soft), 0) }
}

/// Something on the screen, and how round it is. In points from the top left. Nil: as round as the rows say.
public struct LitThing: Equatable, Sendable {
    public var frame: CGRect
    public var corner: Double?
    public init(_ frame: CGRect, corner: Double? = nil) { (self.frame, self.corner) = (frame, corner) }

    /// How round the windows of this macOS are.
    public static var windowCorner: Double { if #available(macOS 26, *) { 16 } else { 10 } }
}

private extension AnimationLook {
    /// A curve can't be aimed anew on the way, a spring can. It takes as long.
    var goes: Spring {
        switch self {
        case .spring(let response, let damping): Spring(response: response, dampingRatio: damping)
        case .easeOut(let seconds), .curve(_, _, _, _, let seconds): Spring(duration: seconds, bounce: 0)
        }
    }
}

// MARK: - How it moves

/// The light at one moment.
public struct LightOnNow: Equatable, Sendable {
    public struct Lit: Equatable, Sendable {
        public var frame: CGRect
        public var corner: Double
        /// How much of the light is there.
        public var share: Double

        /// How far a point is from it. Not more than 0 inside.
        func distance(to point: CGPoint) -> Double {
            let corner = min(corner, frame.width / 2, frame.height / 2)
            let x = max(abs(point.x - frame.midX) - frame.width / 2 + corner, 0), y = max(abs(point.y - frame.midY) - frame.height / 2 + corner, 0)
            return (x * x + y * y).squareRoot() - corner
        }
    }

    /// How much of the dark is there: 0 is day.
    public var share: Double
    public var lit: [Lit]

    public init(share: Double = 0, lit: [Lit] = []) { (self.share, self.lit) = (share, lit) }

    /// How dark it is here, 0 to 1.
    public func dark(at point: CGPoint, _ look: LightOnLook) -> Double {
        lit.reduce(share) { min($0, share * (1 - $1.share * (1 - look.fall($1.distance(to: point) - look.around)))) }
    }
}

/// Where the light is, and how it gets to where it is wanted. It can be sent on at any moment, also while it is on its way.
public struct LightOnMotion {
    /// One number on its way.
    private struct Way {
        var at: Double, speed = 0.0
        init(_ at: Double) { self.at = at }
        /// Nil: it is there at once.
        mutating func go(to goal: Double, _ spring: Spring?, by seconds: Double) {
            guard let spring else { return (at, speed) = (goal, 0) }
            spring.update(value: &at, velocity: &speed, target: goal, deltaTime: seconds)
        }
        func isAt(_ goal: Double, within: Double) -> Bool { abs(at - goal) < within && abs(speed) < within * 10 }
    }
    private struct Lit {
        var goal: LitThing, isWanted = true
        var x, y, width, height, corner, share: Way

        init(_ goal: LitThing, from frame: CGRect, corner: Double, share: Double) {
            self.goal = goal
            (x, y, width, height, self.corner, self.share) = (Way(frame.minX), Way(frame.minY), Way(frame.width), Way(frame.height), Way(corner), Way(share))
        }
        var frame: CGRect { CGRect(x: x.at, y: y.at, width: max(width.at, 0), height: max(height.at, 0)) }
        /// How much of the two is in both.
        func overlaps(_ other: CGRect) -> Double {
            let both = goal.frame.intersection(other)
            guard !both.isNull else { return 0 }
            let shared = both.width * both.height
            return shared / max(goal.frame.width * goal.frame.height + other.width * other.height - shared, 1)
        }
    }

    private let look: LightOnLook
    /// Reduce Motion: nothing glides. One light goes out and the next one comes on.
    private let isCalm: Bool
    private let glide, arrive, leave: Spring
    private var dark = Way(0), isDark = false
    private var lit: [Lit] = []

    public init(_ look: LightOnLook, isCalm: Bool) {
        (self.look, self.isCalm) = (look, isCalm)
        (glide, arrive, leave) = (look.glide.goes, look.arrive.goes, look.leave.goes)
    }

    /// It is day, and nothing is on its way.
    public var isGone: Bool { !isDark && dark.at < 0.002 }
    /// Nothing changes any more until it is sent somewhere else.
    public var isStill: Bool {
        isGone || isDark && dark.isAt(1, within: 0.002) && lit.allSatisfy { one in
            one.isWanted && one.share.isAt(1, within: 0.002) && one.x.isAt(one.goal.frame.minX, within: 0.1) && one.y.isAt(one.goal.frame.minY, within: 0.1)
                && one.width.isAt(one.goal.frame.width, within: 0.1) && one.height.isAt(one.goal.frame.height, within: 0.1)
        }
    }

    public var now: LightOnNow {
        func part(_ value: Double) -> Double { min(max(value, 0), 1) }
        return LightOnNow(share: part(dark.at), lit: lit.map { .init(frame: $0.frame, corner: max($0.corner.at, 0), share: part($0.share.at)) })
    }

    /// One frame further. `things`: what is wanted in the light now. None: it is dark, and nothing is lit. Nil: it is day.
    public mutating func go(to things: [LitThing]?, by seconds: Double) {
        isDark = things != nil
        if let things { want(things) }
        dark.go(to: isDark ? 1 : 0, isDark ? arrive : leave, by: seconds)
        if isGone { (lit, dark) = ([], Way(0)) }
        for at in lit.indices {
            let to = lit[at].goal.frame, way = isCalm ? nil : glide
            lit[at].x.go(to: to.minX, way, by: seconds)
            lit[at].y.go(to: to.minY, way, by: seconds)
            lit[at].width.go(to: to.width, way, by: seconds)
            lit[at].height.go(to: to.height, way, by: seconds)
            lit[at].corner.go(to: lit[at].goal.corner ?? look.corner, way, by: seconds)
            lit[at].share.go(to: lit[at].isWanted ? 1 : 0, lit[at].isWanted ? arrive : leave, by: seconds)
        }
        lit.removeAll { !$0.isWanted && $0.share.at < 0.004 }
    }

    private mutating func want(_ things: [LitThing]) {
        let here = lit.indices.filter { lit[$0].isWanted }
        // One light, and one thing: it goes there.
        if !isCalm, here.count == 1, things.count == 1 { return lit[here[0]].goal = things[0] }
        var left = here
        for thing in things {
            // Of several each one stays with what it is on, wherever that is moved.
            if let same = left.max(by: { lit[$0].overlaps(thing.frame) < lit[$1].overlaps(thing.frame) }), lit[same].overlaps(thing.frame) > 0.3 {
                lit[same].goal = thing
                left.removeAll { $0 == same }
            } else {
                // As the dark comes up the light closes in on it. When it is dark already, it comes on where it is.
                let begins = lit.isEmpty && dark.at < 0.05, far = begins && !isCalm ? look.edge : 0
                lit.append(Lit(thing, from: thing.frame.insetBy(dx: -far, dy: -far), corner: (thing.corner ?? look.corner) + far, share: begins ? 1 : 0))
            }
        }
        for at in left { lit[at].isWanted = false }
    }
}

// MARK: - What is to be seen

/// The dark over one screen, with the light in it. It lies over everything in its window, and every click goes through it.
/// With Reduce Transparency it is only dark.
public final class LightOnView: NSView {
    /// How many points one step of the mask is: it is soft everywhere, so it can be small.
    private static let step = 4.0

    private let look: LightOnLook, colours: MacLook
    private let soft = NSView(), shade = NSView(), softHole = CALayer(), shadeHole = CALayer()
    private let falls: [Double]
    private var shown: LightOnNow?, area = CGRect.zero

    public init(_ colours: MacLook = .current) {
        look = colours.rows()
        self.colours = colours
        falls = (0...256).map { [look] in look.fall(Double($0) / 256 * look.edge) }
        super.init(frame: .zero)
        wantsLayer = true
        let glass = NSVisualEffectView()
        (glass.material, glass.blendingMode, glass.state, glass.appearance) = (.fullScreenUI, .behindWindow, .active, NSAppearance(named: .darkAqua))
        glass.autoresizingMask = [.width, .height]
        soft.addSubview(glass)
        for (one, hole) in [(soft, softHole), (shade, shadeHole)] {
            one.wantsLayer = true
            one.autoresizingMask = [.width, .height]
            (hole.contentsGravity, hole.magnificationFilter) = (.resize, .linear)
            one.layer?.mask = hole
            addSubview(one)
        }
        isHidden = true
    }

    public required init?(coder: NSCoder) { nil }

    public override var isFlipped: Bool { true }
    public override func hitTest(_ point: NSPoint) -> NSView? { nil }
    public override func isAccessibilityElement() -> Bool { false }

    /// `area`: what this view covers, in the same points as the things. `dark`: as dark as this at least, where words stand on it.
    /// `shade`: how much of that dark there is. Under a lamp that makes a dark of its own, 0 leaves only the softness. With Reduce
    /// Transparency there is no softness, and all of the dark stands in for it: what lies behind can't be read there either.
    public func show(_ now: LightOnNow, in area: CGRect, atLeast dark: Double = 0, shade part: Double = 1) {
        let isSeen = now.share > 0.002
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        if isHidden == isSeen { isHidden = !isSeen }
        guard isSeen else { return shown = nil }
        let isPlain = NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency
        let colour = NSColor(colours.colour(isPlain ? look.dark : look.mac.dark, scheme: NSApp.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? .dark : .light))
        shade.layer?.backgroundColor = colour.withAlphaComponent(max(colour.alphaComponent, dark) * (isPlain ? 1 : part)).cgColor
        guard now != shown || area != self.area || shadeHole.frame != bounds || soft.isHidden != isPlain else { return }
        (shown, self.area, shadeHole.frame, softHole.frame, soft.isHidden) = (now, area, bounds, bounds, isPlain)
        let darks = now.darks(of: area, step: Self.step, look, falls)
        softHole.contents = isPlain ? nil : darks.mask(look.soft(at:))
        shadeHole.contents = darks.mask { [look] in isPlain ? $0 : look.shade(at: $0) }
    }
}

/// How dark it is all over an area, in small squares, row by row.
struct LightOnDarks {
    let wide, high: Int
    var all: [Double]

    /// A small picture that covers as much as `part` says where it is this dark: black, and only as much of it.
    func mask(_ part: (Double) -> Double) -> CGImage? {
        let bytes = all.map { UInt32((part($0) * 255).rounded()) << 24 }.withUnsafeBytes { Data($0) }
        guard let from = CGDataProvider(data: bytes as CFData), let space = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        return CGImage(width: wide, height: high, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: wide * 4, space: space,
                       bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue), provider: from, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
    }
}

extension LightOnNow {
    /// `falls`: `look.fall` from 0 to `edge`, in even steps.
    func darks(of area: CGRect, step: Double, _ look: LightOnLook, _ falls: [Double]) -> LightOnDarks {
        let wide = max(Int((area.width / step).rounded(.up)), 1), high = max(Int((area.height / step).rounded(.up)), 1)
        let across = area.width / Double(wide), down = area.height / Double(high)
        var darks = LightOnDarks(wide: wide, high: high, all: [Double](repeating: share, count: wide * high))
        for one in lit where one.share > 0 {
            let reach = one.frame.insetBy(dx: -look.around - look.edge, dy: -look.around - look.edge).intersection(area)
            guard !reach.isNull else { continue }
            let columns = max(Int((reach.minX - area.minX) / across), 0)..<min(Int(((reach.maxX - area.minX) / across).rounded(.up)), wide)
            let rows = max(Int((reach.minY - area.minY) / down), 0)..<min(Int(((reach.maxY - area.minY) / down).rounded(.up)), high)
            for row in rows {
                for column in columns {
                    let far = one.distance(to: CGPoint(x: area.minX + (Double(column) + 0.5) * across, y: area.minY + (Double(row) + 0.5) * down)) - look.around
                    let fall = far <= 0 ? falls[0] : far >= look.edge ? 1 : falls[Int((far / look.edge * Double(falls.count - 1)).rounded())], at = row * wide + column
                    darks.all[at] = min(darks.all[at], share * (1 - one.share * (1 - fall)))
                }
            }
        }
        return darks
    }

    /// The same over a picture of a screen, for a file: macOS blurs only what is on a real one. `keeps`: how much light its soft layer lets
    /// through, for whoever brings the dark themself and gets that on top.
    public func over(_ desk: CGImage, area: CGRect, _ colours: MacLook = .current, isDark: Bool, atLeast dark: Double = 0, shade part: Double = 1, keeps: Double = 1) -> CGImage? {
        let look: LightOnLook = colours.rows(), whole = CGRect(x: 0, y: 0, width: desk.width, height: desk.height), scale = Double(desk.width) / area.width
        let falls = (0...256).map { look.fall(Double($0) / 256 * look.edge) }, own = NSColor(colours.colour(look.dark, scheme: isDark ? .dark : .light)).usingColorSpace(.sRGB) ?? .black
        // Mixed in the screen's own numbers, as macOS does it. Core Image's own way would leave the dark far too bright.
        let all = darks(of: area, step: 2, look, falls)
        guard let softly = all.mask(look.soft(at:)), let darkly = all.mask({ $0 }), let space = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        let shade = CIColor(red: own.redComponent, green: own.greenComponent, blue: own.blueComponent, alpha: max(own.alphaComponent, dark) * part), page = CIImage(cgImage: desk)
        func lay(_ cover: CIImage, over page: CIImage, through mask: CGImage) -> CIImage {
            let cut = CIImage(cgImage: mask).transformed(by: CGAffineTransform(scaleX: whole.width / Double(mask.width), y: whole.height / Double(mask.height))).clampedToExtent().cropped(to: whole)
            return cover.applyingFilter("CIBlendWithAlphaMask", parameters: [kCIInputBackgroundImageKey: page, kCIInputMaskImageKey: cut])
        }
        let glass = CIImage(color: CIColor(red: 0, green: 0, blue: 0, alpha: 1 - keeps)).composited(over: page.clampedToExtent().applyingGaussianBlur(sigma: look.blur * scale))
        let soft = lay(glass.cropped(to: whole), over: page, through: softly)
        let both = lay(CIImage(color: shade).cropped(to: whole).composited(over: soft), over: soft, through: darkly)
        return CIContext(options: [.workingColorSpace: space]).createCGImage(both, from: whole, format: .RGBA8, colorSpace: space)
    }
}

/// The same for a place that has no clock of its own. It fills what it is given, and the things are in its own points.
public struct LightOn: NSViewRepresentable {
    private let things: [LitThing]?
    private let dark: Double
    @Environment(\.macLook) private var look
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// None: it is dark, and nothing is lit. Nil: it is day. `dark`: as dark as this at least.
    public init(_ things: [LitThing]?, atLeast dark: Double = 0) { (self.things, self.dark) = (things, dark) }

    public func makeNSView(context: Context) -> Clock { Clock(look, isCalm: reduceMotion) }
    public func updateNSView(_ view: Clock, context: Context) { view.go(to: things, atLeast: dark) }

    /// Draws a frame at a time, and none while nothing moves.
    public final class Clock: NSView {
        private let view: LightOnView
        private var motion: LightOnMotion, things: [LitThing]?, dark = 0.0
        private var frames: CADisplayLink?, last = 0.0

        init(_ look: MacLook, isCalm: Bool) {
            (view, motion) = (LightOnView(look), LightOnMotion(look.rows(), isCalm: isCalm))
            super.init(frame: .zero)
            view.autoresizingMask = [.width, .height]
            addSubview(view)
        }

        required init?(coder: NSCoder) { nil }

        public override var isFlipped: Bool { true }
        public override func hitTest(_ point: NSPoint) -> NSView? { nil }

        func go(to things: [LitThing]?, atLeast dark: Double) {
            guard things != self.things || dark != self.dark else { return }
            (self.things, self.dark) = (things, dark)
            wake()
        }

        private func wake() {
            guard frames == nil, window != nil else { return }
            last = 0
            frames = displayLink(target: self, selector: #selector(frame(_:)))
            frames?.add(to: .main, forMode: .common)
        }

        @objc private func frame(_ link: CADisplayLink) {
            motion.go(to: things, by: last == 0 ? link.duration : min(max(link.targetTimestamp - last, 0), 0.1))
            last = link.targetTimestamp
            view.show(motion.now, in: bounds, atLeast: dark)
            if motion.isStill { stop() }
        }

        private func stop() {
            frames?.invalidate()
            frames = nil
        }

        public override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if window == nil { stop() } else { wake() }
        }
    }
}
