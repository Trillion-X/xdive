import AppKit
import CoreGraphics
import Foundation
import SwiftUI

// MARK: - Open-DATA Pointer Style Identifier (Uniform Across Humans & AI Actors)

/// Open, DATA-driven cursor pointer style identifier usable identically by human and AI actors.
/// Backed by an arbitrary non-empty `String` ID (e.g. `"standard"`, `"stretchy_arm"`, `"gaze-fovea-ring"`,
/// `"gaze-glass-halo"`, or any skin declared in `cursor-collection.json`) with zero closed enum cases.
public struct PointerStyleID: RawRepresentable, Codable, Hashable, Equatable, Sendable, ExpressibleByStringLiteral, CustomStringConvertible {
    public let rawValue: String

    public static let standard = PointerStyleID(unchecked: "standard")
    public static let stretchyArm = PointerStyleID(unchecked: "stretchy_arm")

    /// Known built-in presets exposed for default UI pickers; arbitrary custom IDs are always valid.
    public static let builtInPresets: [PointerStyleID] = [.standard, .stretchyArm]
    /// Source-compatible preset list for UI pickers.
    public static var allCases: [PointerStyleID] { builtInPresets }

    public static let userDefaultsKey = "xdive.pointerStyle"

    private init(unchecked rawValue: String) {
        self.rawValue = rawValue
    }

    public init?(rawValue: String) {
        let trimmed = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        self.rawValue = trimmed
    }

    public init(_ rawValue: String) {
        let trimmed = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
        self.rawValue = trimmed.isEmpty ? Self.standard.rawValue : trimmed
    }

    public init(stringLiteral value: String) {
        self.init(value)
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let raw = try container.decode(String.self)
        guard let parsed = PointerStyleID(rawValue: raw) else {
            throw DecodingError.dataCorruptedError(
                in: container,
                debugDescription: "PointerStyleID cannot be empty"
            )
        }
        self = parsed
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }

    public var description: String { rawValue }

    public var label: String {
        switch rawValue {
        case Self.standard.rawValue:
            return "Standard"
        case Self.stretchyArm.rawValue:
            return "Stretchy Arm"
        default:
            return rawValue
                .split(whereSeparator: { $0 == "_" || $0 == "-" || $0 == " " })
                .filter { !$0.isEmpty }
                .map { word in
                    let s = String(word)
                    return s.prefix(1).uppercased() + s.dropFirst()
                }
                .joined(separator: " ")
        }
    }

    public static func load(from defaults: UserDefaults = .standard) -> PointerStyleID {
        guard let raw = defaults.string(forKey: userDefaultsKey),
              let parsed = PointerStyleID(rawValue: raw) else {
            return .standard
        }
        return parsed
    }

    public func save(to defaults: UserDefaults = .standard) {
        defaults.set(rawValue, forKey: Self.userDefaultsKey)
    }
}

/// Source-compatible alias pointing existing consumers to the open-DATA `PointerStyleID` type.
public typealias PointerStyle = PointerStyleID

// MARK: - Stretchy Pointing Arm Physics & Geometry (`pathetic.com`-inspired 3-part elastic arm)

/// Which screen/viewport edge anchors the arm's shoulder cuff.
public enum StretchyArmEdge: String, Codable, Equatable, Sendable {
    case left, right, top, bottom
}

/// Tunable spring & elastic boundary return parameters for the 3-part pointing arm.
public struct StretchyArmPhysicsConfig: Equatable, Sendable {
    public var elbowStiffness: CGFloat = 190
    public var elbowDamping: CGFloat = 17
    public var wristStiffness: CGFloat = 290
    public var wristDamping: CGFloat = 22
    /// Elastic Boundary Return spring stiffness when the arm overshoots viewport bounds.
    public var boundaryReturnStiffness: CGFloat = 340
    public var maxStretchLength: CGFloat = 1600
    public var baseSleeveWidth: CGFloat = 26
    public var minSleeveWidth: CGFloat = 11
    public var pokeStiffness: CGFloat = 380
    public var pokeDamping: CGFloat = 15
    public var maxPokeOffset: CGFloat = 24
    public var elbowSagFactor: CGFloat = 0.14
    public var maxElbowSag: CGFloat = 76
    public var handLength: CGFloat = 40

    /// Loaded from the canonical `tool:place-stickers-and-gifs-on-a-layer` open-DATA contract
    /// (`tools/place-stickers-and-gifs-on-a-layer/read-data/stretchy-arm-physics.json`),
    /// with compiled fallback defaults.
    public static let `default`: StretchyArmPhysicsConfig = loadFromBundle(.xdiveClient)

    public init() {}

    private struct SpecDoc: Decodable {
        struct Physics: Decodable {
            let elbow_stiffness: Double?
            let elbow_damping: Double?
            let wrist_stiffness: Double?
            let wrist_damping: Double?
            let boundary_return_stiffness: Double?
            let max_stretch_length: Double?
            let base_sleeve_width: Double?
            let min_sleeve_width: Double?
            let poke_stiffness: Double?
            let poke_damping: Double?
            let max_poke_offset: Double?
            let elbow_sag_factor: Double?
            let max_elbow_sag: Double?
            let hand_length: Double?
        }
        let physics: Physics
    }

    public static func loadFromBundle(_ bundle: Bundle) -> StretchyArmPhysicsConfig {
        var cfg = StretchyArmPhysicsConfig()
        var urls: [URL] = []
        if let readDataDir = StickerCatalog.resolveReadDataDirectory(bundle: bundle) {
            urls.append(readDataDir.appendingPathComponent("stretchy-arm-physics.json"))
        }
        if let u = bundle.url(forResource: "stretchy-arm-physics", withExtension: "json", subdirectory: "Stickers") {
            urls.append(u)
        }
        if let u = bundle.url(forResource: "stretchy-arm-physics", withExtension: "json") {
            urls.append(u)
        }
        for url in urls {
            if let data = try? Data(contentsOf: url),
               let doc = try? JSONDecoder().decode(SpecDoc.self, from: data) {
                let p = doc.physics
                if let v = p.elbow_stiffness { cfg.elbowStiffness = CGFloat(v) }
                if let v = p.elbow_damping { cfg.elbowDamping = CGFloat(v) }
                if let v = p.wrist_stiffness { cfg.wristStiffness = CGFloat(v) }
                if let v = p.wrist_damping { cfg.wristDamping = CGFloat(v) }
                if let v = p.boundary_return_stiffness { cfg.boundaryReturnStiffness = CGFloat(v) }
                if let v = p.max_stretch_length { cfg.maxStretchLength = CGFloat(v) }
                if let v = p.base_sleeve_width { cfg.baseSleeveWidth = CGFloat(v) }
                if let v = p.min_sleeve_width { cfg.minSleeveWidth = CGFloat(v) }
                if let v = p.poke_stiffness { cfg.pokeStiffness = CGFloat(v) }
                if let v = p.poke_damping { cfg.pokeDamping = CGFloat(v) }
                if let v = p.max_poke_offset { cfg.maxPokeOffset = CGFloat(v) }
                if let v = p.elbow_sag_factor { cfg.elbowSagFactor = CGFloat(v) }
                if let v = p.max_elbow_sag { cfg.maxElbowSag = CGFloat(v) }
                if let v = p.hand_length { cfg.handLength = CGFloat(v) }
                return cfg
            }
        }
        return cfg
    }
}

/// Deterministic 3-part geometry snapshot for rendering and unit-testing the pointing arm:
/// 1. Shoulder cuff anchored flush at viewport edge (`shoulder`, `cuffAngle`, `cuffWidth`)
/// 2. Elastic stretch sleeve (`shoulder -> elbow -> wrist`, `upperArmWidth`, `forearmWidth`, `stretchRatio`)
/// 3. Expressive pointing hand + fingertip (`handOrigin`, `tip`, `handAngle`, `pokeOffset`, `pokeRingProgress`)
public struct StretchyArmGeometry: Equatable, Sendable {
    public let edge: StretchyArmEdge
    public let shoulder: CGPoint
    public let elbow: CGPoint
    public let wrist: CGPoint
    public let handOrigin: CGPoint
    public let tip: CGPoint
    public let cuffAngle: CGFloat
    public let handAngle: CGFloat
    public let cuffWidth: CGFloat
    public let upperArmWidth: CGFloat
    public let forearmWidth: CGFloat
    public let stretchRatio: CGFloat
    public let pokeOffset: CGFloat
    public let pokeRingProgress: Double

    public var armLength: CGFloat {
        hypot(tip.x - shoulder.x, tip.y - shoulder.y)
    }

    public var isFinite: Bool {
        shoulder.x.isFinite && shoulder.y.isFinite
            && elbow.x.isFinite && elbow.y.isFinite
            && wrist.x.isFinite && wrist.y.isFinite
            && handOrigin.x.isFinite && handOrigin.y.isFinite
            && tip.x.isFinite && tip.y.isFinite
            && cuffAngle.isFinite && handAngle.isFinite
            && upperArmWidth.isFinite && forearmWidth.isFinite
            && stretchRatio.isFinite && pokeOffset.isFinite
    }

    /// The same arm in the points of another screen or view.
    public func offset(dx: CGFloat, dy: CGFloat) -> StretchyArmGeometry {
        let moved = { (point: CGPoint) in CGPoint(x: point.x + dx, y: point.y + dy) }
        return StretchyArmGeometry(
            edge: edge, shoulder: moved(shoulder), elbow: moved(elbow), wrist: moved(wrist), handOrigin: moved(handOrigin), tip: moved(tip),
            cuffAngle: cuffAngle, handAngle: handAngle, cuffWidth: cuffWidth, upperArmWidth: upperArmWidth, forearmWidth: forearmWidth,
            stretchRatio: stretchRatio, pokeOffset: pokeOffset, pokeRingProgress: pokeRingProgress
        )
    }
}

/// Stateful per-actor elastic spring solver for the 3-part Stretchy Pointing Arm.
/// Pure CoreGraphics math — deterministic, bounded, and identical for human and AI actors.
public struct StretchyArmSpringState: Equatable, Sendable {
    public var elbow: CGPoint
    public var elbowVelocity: CGPoint
    public var wrist: CGPoint
    public var wristVelocity: CGPoint
    public var pokeOffset: CGFloat
    public var pokeVelocity: CGFloat
    public var pokeRingProgress: Double
    public var initialized: Bool

    public init() {
        self.elbow = .zero
        self.elbowVelocity = .zero
        self.wrist = .zero
        self.wristVelocity = .zero
        self.pokeOffset = 0
        self.pokeVelocity = 0
        self.pokeRingProgress = 1.0
        self.initialized = false
    }

    /// Selects the natural viewport edge anchor for a target point (side-anchored left/right by default
    /// so the pointing arm reaches cleanly across the workspace like `pathetic.com`).
    public static func resolvedEdge(
        for target: CGPoint,
        in viewport: CGRect,
        preferredEdge: StretchyArmEdge? = nil
    ) -> StretchyArmEdge {
        if let preferredEdge { return preferredEdge }
        return target.x >= viewport.midX ? .right : .left
    }

    /// Computes the shoulder anchor flush on the chosen viewport edge, keeping a calm offset so the
    /// sleeve arcs organically into the target.
    public static func shoulderAnchor(
        for target: CGPoint,
        in viewport: CGRect,
        edge: StretchyArmEdge
    ) -> CGPoint {
        let safeW = max(1, viewport.width)
        let safeH = max(1, viewport.height)
        let insetY = min(56, safeH * 0.16)
        let insetX = min(56, safeW * 0.16)
        let clampedY = min(viewport.maxY - insetY, max(viewport.minY + insetY, target.y + safeH * 0.10))
        let clampedX = min(viewport.maxX - insetX, max(viewport.minX + insetX, target.x))

        switch edge {
        case .left:
            return CGPoint(x: viewport.minX, y: clampedY)
        case .right:
            return CGPoint(x: viewport.maxX, y: clampedY)
        case .top:
            return CGPoint(x: clampedX, y: viewport.minY)
        case .bottom:
            return CGPoint(x: clampedX, y: viewport.maxY)
        }
    }

    /// Triggers an elastic poke impulse (axial lunge + spring rebound + ripple ring) on click/poke.
    public mutating func triggerPoke(strength: CGFloat = 1.0, config: StretchyArmPhysicsConfig = .default) {
        let clamped = min(1.5, max(0.25, strength.isFinite ? strength : 1.0))
        pokeVelocity += 240 * clamped
        pokeOffset = min(config.maxPokeOffset, pokeOffset + 6 * clamped)
        pokeRingProgress = 0.0
    }

    /// Advances the 3-part spring system by `dt` seconds with Elastic Boundary Return clamping.
    @discardableResult
    public mutating func advance(
        target rawTarget: CGPoint,
        in viewport: CGRect,
        dt rawDt: Double,
        preferredEdge: StretchyArmEdge? = nil,
        config: StretchyArmPhysicsConfig = .default
    ) -> StretchyArmGeometry {
        let safeViewport = CGRect(
            x: viewport.origin.x.isFinite ? viewport.origin.x : 0,
            y: viewport.origin.y.isFinite ? viewport.origin.y : 0,
            width: max(64, viewport.width.isFinite ? viewport.width : 1280),
            height: max(64, viewport.height.isFinite ? viewport.height : 800)
        )
        let target = CGPoint(
            x: rawTarget.x.isFinite ? rawTarget.x : safeViewport.midX,
            y: rawTarget.y.isFinite ? rawTarget.y : safeViewport.midY
        )

        let edge = Self.resolvedEdge(for: target, in: safeViewport, preferredEdge: preferredEdge)
        let shoulder = Self.shoulderAnchor(for: target, in: safeViewport, edge: edge)

        let dx = target.x - shoulder.x
        let dy = target.y - shoulder.y
        let dist = max(1, hypot(dx, dy))
        let ux = dx / dist
        let uy = dy / dist

        let handBack = min(config.handLength, dist * 0.42)
        let desiredWrist = CGPoint(
            x: target.x - ux * handBack,
            y: target.y - uy * handBack
        )
        let sag = min(config.maxElbowSag, dist * config.elbowSagFactor)
        let desiredElbow = CGPoint(
            x: shoulder.x + (desiredWrist.x - shoulder.x) * 0.48,
            y: shoulder.y + (desiredWrist.y - shoulder.y) * 0.48 + sag
        )

        let dt = CGFloat(min(1.0 / 20.0, max(0.0, rawDt.isFinite ? rawDt : 0)))
        if !initialized {
            elbow = desiredElbow
            elbowVelocity = .zero
            wrist = desiredWrist
            wristVelocity = .zero
            initialized = true
        } else if dt > 0 {
            // Sub-step once for extra spring stability even at low frame rates
            let subSteps = 2
            let h = dt / CGFloat(subSteps)
            let elasticBounds = safeViewport.insetBy(dx: -24, dy: -24)
            for _ in 0..<subSteps {
                stepSpring(
                    pos: &elbow,
                    vel: &elbowVelocity,
                    target: desiredElbow,
                    stiffness: config.elbowStiffness,
                    damping: config.elbowDamping,
                    bounds: elasticBounds,
                    boundaryStiffness: config.boundaryReturnStiffness,
                    dt: h
                )
                stepSpring(
                    pos: &wrist,
                    vel: &wristVelocity,
                    target: desiredWrist,
                    stiffness: config.wristStiffness,
                    damping: config.wristDamping,
                    bounds: elasticBounds,
                    boundaryStiffness: config.boundaryReturnStiffness,
                    dt: h
                )

                // Elastic poke compression & spring return oscillator
                let pokeAccel = -config.pokeStiffness * pokeOffset - config.pokeDamping * pokeVelocity
                pokeVelocity += pokeAccel * h
                pokeOffset += pokeVelocity * h
                pokeOffset = min(config.maxPokeOffset, max(-config.maxPokeOffset * 0.6, pokeOffset))
            }
            if pokeRingProgress < 1.0 {
                pokeRingProgress = min(1.0, pokeRingProgress + Double(dt) * 2.4)
            }
        }

        // Elastic boundary return hard safety envelope (guarantees coordinates never escape NaN/infinity)
        let safeEnvelope = safeViewport.insetBy(dx: -48, dy: -48)
        elbow = clampPoint(elbow, to: safeEnvelope)
        wrist = clampPoint(wrist, to: safeEnvelope)

        let stretchRatio = min(1.0, dist / max(1, config.maxStretchLength))
        // Volume-preserving elastic sleeve taper: stretches thinner as distance increases
        let upperW = config.baseSleeveWidth - (config.baseSleeveWidth - config.minSleeveWidth) * stretchRatio * 0.65
        let forearmW = config.baseSleeveWidth * 0.84 - (config.baseSleeveWidth * 0.84 - config.minSleeveWidth) * stretchRatio * 0.85

        let cuffAngle = atan2(elbow.y - shoulder.y, elbow.x - shoulder.x)
        let handVecX = target.x - wrist.x
        let handVecY = target.y - wrist.y
        let handAngle = hypot(handVecX, handVecY) > 0.5 ? atan2(handVecY, handVecX) : atan2(uy, ux)

        // Apply axial poke spring displacement along the pointing direction
        let pokeShiftX = cos(handAngle) * pokeOffset * 0.45
        let pokeShiftY = sin(handAngle) * pokeOffset * 0.45
        let effectiveTip = CGPoint(x: target.x + pokeShiftX, y: target.y + pokeShiftY)
        let effectiveWrist = CGPoint(x: wrist.x + pokeShiftX * 0.4, y: wrist.y + pokeShiftY * 0.4)

        return StretchyArmGeometry(
            edge: edge,
            shoulder: shoulder,
            elbow: elbow,
            wrist: effectiveWrist,
            handOrigin: effectiveWrist,
            tip: effectiveTip,
            cuffAngle: cuffAngle,
            handAngle: handAngle,
            cuffWidth: upperW * 1.28,
            upperArmWidth: max(config.minSleeveWidth, upperW),
            forearmWidth: max(config.minSleeveWidth * 0.9, forearmW),
            stretchRatio: stretchRatio,
            pokeOffset: pokeOffset,
            pokeRingProgress: pokeRingProgress
        )
    }

    private func stepSpring(
        pos: inout CGPoint,
        vel: inout CGPoint,
        target: CGPoint,
        stiffness: CGFloat,
        damping: CGFloat,
        bounds: CGRect,
        boundaryStiffness: CGFloat,
        dt: CGFloat
    ) {
        var ax = (target.x - pos.x) * stiffness - vel.x * damping
        var ay = (target.y - pos.y) * stiffness - vel.y * damping

        // Elastic Boundary Return restoring force when outside bounds
        if pos.x < bounds.minX {
            ax += (bounds.minX - pos.x) * boundaryStiffness
        } else if pos.x > bounds.maxX {
            ax += (bounds.maxX - pos.x) * boundaryStiffness
        }
        if pos.y < bounds.minY {
            ay += (bounds.minY - pos.y) * boundaryStiffness
        } else if pos.y > bounds.maxY {
            ay += (bounds.maxY - pos.y) * boundaryStiffness
        }

        vel.x += ax * dt
        vel.y += ay * dt
        pos.x += vel.x * dt
        pos.y += vel.y * dt
    }

    private func clampPoint(_ p: CGPoint, to rect: CGRect) -> CGPoint {
        CGPoint(
            x: min(rect.maxX, max(rect.minX, p.x.isFinite ? p.x : rect.midX)),
            y: min(rect.maxY, max(rect.minY, p.y.isFinite ? p.y : rect.midY))
        )
    }
}

// MARK: - SwiftUI 3-Part Stretchy Pointing Arm Renderer

/// Renders the 3-part elastic spring pointing arm (Shoulder Cuff -> Stretchy Sleeve -> Pointing Hand + Poke Ripple).
/// Strictly click-through (`allowsHitTesting(false)`), usable identically for human and AI actors.
public struct StretchyPointingArmView: View {
    public let geometry: StretchyArmGeometry
    public let accent: Color
    public var actorLabel: String?

    public init(
        geometry: StretchyArmGeometry,
        accent: Color = Theme.Palette.canopy,
        actorLabel: String? = nil
    ) {
        self.geometry = geometry
        self.accent = accent
        self.actorLabel = actorLabel
    }

    public var body: some View {
        Canvas { ctx, _ in
            guard geometry.isFinite else { return }

            // 0. Impact poke ripple ring at fingertip when bouncing
            if geometry.pokeRingProgress < 0.99 {
                let p = geometry.pokeRingProgress
                let r = CGFloat(8 + 26 * p)
                let ringRect = CGRect(x: geometry.tip.x - r, y: geometry.tip.y - r, width: r * 2, height: r * 2)
                ctx.stroke(
                    Path(ellipseIn: ringRect),
                    with: .color(accent.opacity(max(0, 0.72 * (1 - p)))),
                    lineWidth: max(1.0, 3.0 * CGFloat(1 - p))
                )
            }

            // 1. Part 2: Stretchy elastic sleeve (tapered filled contour from shoulder -> elbow -> wrist)
            let sleevePath = Self.taperedSleevePath(geometry: geometry)
            ctx.drawLayer { layer in
                layer.addFilter(.shadow(color: Color.black.opacity(0.24), radius: 8, y: 4))
                layer.fill(sleevePath, with: .color(accent))
                layer.stroke(
                    sleevePath,
                    with: .color(Color(white: 0.08).opacity(0.85)),
                    style: StrokeStyle(lineWidth: 2.2, lineCap: .round, lineJoin: .round)
                )
            }

            // Specular elastic highlight stripe along center curve
            var highlight = Path()
            highlight.move(to: geometry.shoulder)
            highlight.addQuadCurve(to: geometry.wrist, control: geometry.elbow)
            ctx.stroke(
                highlight,
                with: .color(Color.white.opacity(0.26)),
                style: StrokeStyle(lineWidth: max(2.0, geometry.forearmWidth * 0.22), lineCap: .round)
            )

            // 2. Part 1: Edge Anchor Cuff (ribbed collar at the viewport edge)
            Self.drawShoulderCuff(&ctx, geometry: geometry, accent: accent)

            // 3. Part 3: Expressive Pointing Hand aligned to exact cursor tip
            Self.drawPointingHand(&ctx, geometry: geometry, accent: accent)
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    /// Builds a smooth tapered quadratic polygon from shoulder (wider) to wrist (narrower when stretched).
    static func taperedSleevePath(geometry g: StretchyArmGeometry) -> Path {
        let samples = 18
        var leftPts: [CGPoint] = []
        var rightPts: [CGPoint] = []
        leftPts.reserveCapacity(samples + 1)
        rightPts.reserveCapacity(samples + 1)

        for i in 0...samples {
            let t = CGFloat(i) / CGFloat(samples)
            let omt = 1 - t
            let pt = CGPoint(
                x: omt * omt * g.shoulder.x + 2 * omt * t * g.elbow.x + t * t * g.wrist.x,
                y: omt * omt * g.shoulder.y + 2 * omt * t * g.elbow.y + t * t * g.wrist.y
            )
            let tx = 2 * omt * (g.elbow.x - g.shoulder.x) + 2 * t * (g.wrist.x - g.elbow.x)
            let ty = 2 * omt * (g.elbow.y - g.shoulder.y) + 2 * t * (g.wrist.y - g.elbow.y)
            let len = max(0.001, hypot(tx, ty))
            let nx = -ty / len
            let ny = tx / len
            let halfW = (g.upperArmWidth * (1 - t) + g.forearmWidth * t) * 0.5
            leftPts.append(CGPoint(x: pt.x + nx * halfW, y: pt.y + ny * halfW))
            rightPts.append(CGPoint(x: pt.x - nx * halfW, y: pt.y - ny * halfW))
        }

        var path = Path()
        if let first = leftPts.first {
            path.move(to: first)
            for p in leftPts.dropFirst() { path.addLine(to: p) }
            for p in rightPts.reversed() { path.addLine(to: p) }
            path.closeSubpath()
        }
        return path
    }

    private static func drawShoulderCuff(_ ctx: inout GraphicsContext, geometry g: StretchyArmGeometry, accent: Color) {
        var c = ctx
        c.translateBy(x: g.shoulder.x, y: g.shoulder.y)
        c.rotate(by: Angle(radians: Double(g.cuffAngle)))
        let h = g.cuffWidth
        let cuffRect = CGRect(x: -6, y: -h * 0.5, width: 18, height: h)
        let cuffPath = Path(roundedRect: cuffRect, cornerRadius: 6)
        c.fill(cuffPath, with: .color(accent.opacity(0.95)))
        c.stroke(cuffPath, with: .color(Color(white: 0.08).opacity(0.88)), lineWidth: 2.0)
        let rim = Path(roundedRect: CGRect(x: 5, y: -h * 0.36, width: 3, height: h * 0.72), cornerRadius: 1.5)
        c.fill(rim, with: .color(Color.white.opacity(0.45)))
    }

    private static func drawPointingHand(_ ctx: inout GraphicsContext, geometry g: StretchyArmGeometry, accent: Color) {
        var c = ctx
        let reach = max(24, hypot(g.tip.x - g.handOrigin.x, g.tip.y - g.handOrigin.y))
        let scale = min(1.18, max(0.76, reach / 38.0))
        // Translate to exact fingertip and orient backward along the arm so the index finger tip lands on `g.tip`.
        // Mirror Y when pointing leftward so the thumb stays anatomically upright from both screen edges.
        let pointingLeft = cos(g.handAngle) < 0
        c.translateBy(x: g.tip.x, y: g.tip.y)
        c.rotate(by: Angle(radians: Double(g.handAngle)))
        c.scaleBy(x: scale, y: pointingLeft ? -scale : scale)

        let ink = Color(white: 0.10)
        let skin = Color(red: 1.0, green: 0.85, blue: 0.72)
        let skinShade = Color(red: 0.92, green: 0.72, blue: 0.56)

        // Wristband cuff right at the base of the hand
        let band = Path(roundedRect: CGRect(x: -44, y: -11, width: 10, height: 22), cornerRadius: 4)
        c.fill(band, with: .color(Color.white))
        c.stroke(band, with: .color(ink), lineWidth: 2.0)

        // Palm + curled lower fingers + extended pointing index finger ending cleanly at x = 0, y = 0
        let palmRect = CGRect(x: -36, y: -13, width: 22, height: 26)
        let thumbRect = CGRect(x: -29, y: -17, width: 12, height: 9)
        let fingerRect = CGRect(x: -18, y: -4.5, width: 19, height: 9)

        let palmPath = Path(roundedRect: palmRect, cornerRadius: 9)
        let thumbPath = Path(roundedRect: thumbRect, cornerRadius: 4.5)
        let fingerPath = Path(roundedRect: fingerRect, cornerRadius: 4.5)

        // Crisp unified ink outline behind fill so joints merge smoothly
        c.stroke(thumbPath, with: .color(ink), lineWidth: 4.2)
        c.stroke(palmPath, with: .color(ink), lineWidth: 4.2)
        c.stroke(fingerPath, with: .color(ink), lineWidth: 4.2)

        c.fill(thumbPath, with: .color(skin))
        c.fill(palmPath, with: .color(skin))
        c.fill(fingerPath, with: .color(skin))

        // Curled finger crease detail
        var creases = Path()
        creases.move(to: CGPoint(x: -20, y: 5.5))
        creases.addLine(to: CGPoint(x: -14.5, y: 5.5))
        creases.move(to: CGPoint(x: -21, y: 9.5))
        creases.addLine(to: CGPoint(x: -16, y: 9.5))
        c.stroke(creases, with: .color(skinShade), style: StrokeStyle(lineWidth: 1.6, lineCap: .round))

        // Tiny accent fingertip dot for high-contrast precision over any background
        c.fill(Path(ellipseIn: CGRect(x: -3.5, y: -2.0, width: 4.0, height: 4.0)), with: .color(accent.opacity(0.65)))
    }
}
