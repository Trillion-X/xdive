import CoreGraphics
import Foundation
import SwiftUI

/// DATA-driven geometric shape catalog loaded directly from bundled `Resources/AvatarStyles/agent-shapes.json`
/// (`Trillion-X/tool-registry/tools/show-an-ai-as-a-living-face/read-data/agent-shapes.json`).
public struct AgentShapeCatalog: Sendable, Equatable {
    public struct ShapeSpec: Codable, Hashable, Identifiable, Sendable, Equatable {
        public let id: String
        public let exponent: Double
        public let aspect: Double
        public let lobes: Int
        public let lobeAmplitude: Double

        enum CodingKeys: String, CodingKey {
            case id, exponent, aspect, lobes
            case lobeAmplitude = "lobe_amplitude"
        }

        public init(id: String, exponent: Double, aspect: Double, lobes: Int, lobeAmplitude: Double) {
            self.id = id
            self.exponent = exponent
            self.aspect = aspect
            self.lobes = lobes
            self.lobeAmplitude = lobeAmplitude
        }
    }

    public struct PaletteColor: Codable, Hashable, Identifiable, Sendable, Equatable {
        public let id: String
        public let hex: String

        public var hexValue: UInt32 {
            let clean = hex.trimmingCharacters(in: CharacterSet(charactersIn: "# "))
            return UInt32(clean, radix: 16) ?? 0x3F7F8C
        }

        public init(id: String, hex: String) {
            self.id = id
            self.hex = hex
        }
    }

    public struct StateMotion: Codable, Hashable, Identifiable, Sendable, Equatable {
        public let id: String
        public let bobAmplitude: Double
        public let bobHz: Double
        public let blinkIntervalSec: Double
        public let blinkDurationSec: Double
        public let mouthGain: Double

        enum CodingKeys: String, CodingKey {
            case id
            case bobAmplitude = "bob_amplitude"
            case bobHz = "bob_hz"
            case blinkIntervalSec = "blink_interval_sec"
            case blinkDurationSec = "blink_duration_sec"
            case mouthGain = "mouth_gain"
        }

        public init(id: String, bobAmplitude: Double, bobHz: Double, blinkIntervalSec: Double, blinkDurationSec: Double, mouthGain: Double) {
            self.id = id
            self.bobAmplitude = bobAmplitude
            self.bobHz = bobHz
            self.blinkIntervalSec = blinkIntervalSec
            self.blinkDurationSec = blinkDurationSec
            self.mouthGain = mouthGain
        }
    }

    public struct StateSet: Codable, Hashable, Identifiable, Sendable, Equatable {
        public let id: String
        public let states: [String]
    }

    private struct RawTable: Codable {
        let shapes: [ShapeSpec]
        let palette: [PaletteColor]
        let stateSets: [StateSet]
        let states: [StateMotion]

        enum CodingKeys: String, CodingKey {
            case shapes, palette, states
            case stateSets = "state_sets"
        }
    }

    public let shapes: [ShapeSpec]
    public let palette: [PaletteColor]
    public let stateSets: [StateSet]
    public let states: [StateMotion]

    public static let shared: AgentShapeCatalog = load(from: nil)

    public static func load(from bundle: Bundle? = nil) -> AgentShapeCatalog {
        let bundles: [Bundle] = bundle.map { [$0] } ?? ProviderLogoAssets.candidateBundles
        for resolved in bundles {
            let urls: [URL?] = [
                resolved.url(forResource: "agent-shapes", withExtension: "json", subdirectory: "AvatarStyles"),
                resolved.url(forResource: "agent-shapes", withExtension: "json"),
            ]
            for url in urls.compactMap({ $0 }) {
                if let data = try? Data(contentsOf: url),
                   let parsed = try? JSONDecoder().decode(RawTable.self, from: data),
                   !parsed.shapes.isEmpty, !parsed.palette.isEmpty {
                    return AgentShapeCatalog(
                        shapes: parsed.shapes,
                        palette: parsed.palette,
                        stateSets: parsed.stateSets,
                        states: parsed.states
                    )
                }
            }
        }
        return fallback
    }

    public static let fallback = AgentShapeCatalog(
        shapes: [
            ShapeSpec(id: "orb", exponent: 2, aspect: 1, lobes: 1, lobeAmplitude: 0),
            ShapeSpec(id: "squircle", exponent: 4, aspect: 1, lobes: 1, lobeAmplitude: 0),
            ShapeSpec(id: "diamond", exponent: 1, aspect: 1, lobes: 1, lobeAmplitude: 0),
            ShapeSpec(id: "pebble", exponent: 2, aspect: 0.84, lobes: 1, lobeAmplitude: 0),
            ShapeSpec(id: "wavy-blob", exponent: 2, aspect: 1, lobes: 5, lobeAmplitude: 0.06),
            ShapeSpec(id: "flower", exponent: 2, aspect: 1, lobes: 6, lobeAmplitude: 0.10),
        ],
        palette: [
            PaletteColor(id: "clay", hex: "#d97757"),
            PaletteColor(id: "teal", hex: "#3f7f8c"),
            PaletteColor(id: "plum", hex: "#6b4f8a"),
            PaletteColor(id: "ochre", hex: "#c9a227"),
            PaletteColor(id: "moss", hex: "#4f8a5b"),
            PaletteColor(id: "rose", hex: "#b8475a"),
        ],
        stateSets: [
            StateSet(id: "calm", states: ["idle", "thinking"]),
            StateSet(id: "lively", states: ["idle", "talking", "pleased"]),
            StateSet(id: "watchful", states: ["idle", "talking", "alert"]),
        ],
        states: [
            StateMotion(id: "idle", bobAmplitude: 0.02, bobHz: 0.6, blinkIntervalSec: 3.4, blinkDurationSec: 0.14, mouthGain: 1.0),
            StateMotion(id: "talking", bobAmplitude: 0.03, bobHz: 1.4, blinkIntervalSec: 2.6, blinkDurationSec: 0.14, mouthGain: 1.2),
        ]
    )
}

/// Deterministic geometric traits matching `resolveAgent` in `generated-shape.mjs`.
public struct GeometricActorTraits: Sendable, Equatable {
    public let actorId: String
    public let hash: UInt32
    public let shape: AgentShapeCatalog.ShapeSpec
    public let colour: AgentShapeCatalog.PaletteColor
    public let blink: LivingCharacterTraits.BlinkSchedule

    public static func forActor(
        _ id: String,
        catalog: AgentShapeCatalog = .shared,
        shapeIdOverride: String? = nil,
        colorIdOverride: String? = nil
    ) -> GeometricActorTraits {
        let trimmed = id.trimmingCharacters(in: .whitespacesAndNewlines)
        let key = trimmed.isEmpty ? "xdive" : trimmed
        let h = LivingCharacterTraits.fnv1a32(key)

        let shape: AgentShapeCatalog.ShapeSpec = {
            if let override = shapeIdOverride,
               let match = catalog.shapes.first(where: { $0.id == override }) {
                return match
            }
            return catalog.shapes[Int((h >> 0) % UInt32(catalog.shapes.count))]
        }()

        let colour: AgentShapeCatalog.PaletteColor = {
            if let override = colorIdOverride,
               let match = catalog.palette.first(where: { $0.id == override }) {
                return match
            }
            return catalog.palette[Int((h >> 8) % UInt32(catalog.palette.count))]
        }()

        let phaseFrac = Double((h >> 12) & 0xFF) / 255.0
        let idleMotion = catalog.states.first(where: { $0.id == "idle" })
        let schedule = LivingCharacterTraits.BlinkSchedule(
            firstSec: phaseFrac * 2.2,
            intervalSec: idleMotion?.blinkIntervalSec ?? 3.4,
            durationSec: idleMotion?.blinkDurationSec ?? 0.14
        )
        return GeometricActorTraits(actorId: key, hash: h, shape: shape, colour: colour, blink: schedule)
    }
}

/// Native SwiftUI renderer for the canonical `agent-shape` (Geometric) style from `styles.json` & `agent-shapes.json`.
public struct GeometricAvatarView: View {
    public let actorId: String
    public let shapeIdOverride: String?
    public let colorIdOverride: String?
    public let size: CGFloat
    public let speaking: Bool
    public let speechLevel: Double
    public let circularFrame: Bool
    public let lookOverride: CGPoint?
    public let blinkOverride: Double?
    public let mouthOverride: Double?

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.livingAvatarStatic) private var staticShot

    public init(
        actorId: String,
        shapeIdOverride: String? = nil,
        colorIdOverride: String? = nil,
        size: CGFloat = 36,
        speaking: Bool = false,
        speechLevel: Double = 0,
        circularFrame: Bool = false,
        lookOverride: CGPoint? = nil,
        blinkOverride: Double? = nil,
        mouthOverride: Double? = nil
    ) {
        self.actorId = actorId
        self.shapeIdOverride = shapeIdOverride
        self.colorIdOverride = colorIdOverride
        self.size = size
        self.speaking = speaking
        self.speechLevel = speechLevel
        self.circularFrame = circularFrame
        self.lookOverride = lookOverride
        self.blinkOverride = blinkOverride
        self.mouthOverride = mouthOverride
    }

    private var traits: GeometricActorTraits {
        GeometricActorTraits.forActor(actorId, shapeIdOverride: shapeIdOverride, colorIdOverride: colorIdOverride)
    }

    public var body: some View {
        let paused = reduceMotion || staticShot
        let activeTraits = traits
        return TimelineWhileSeen(paused: paused) { date in
            let now = date.timeIntervalSinceReferenceDate
            let look = lookOverride ?? (paused ? CGPoint(x: 0.12, y: -0.05) : CGPoint(
                x: 0.25 * sin(now * 0.5 + Double(activeTraits.hash & 0xFF) * 0.04),
                y: 0.12 * cos(now * 0.38 + Double((activeTraits.hash >> 8) & 0xFF) * 0.04)
            ))
            let blink = blinkOverride ?? (paused ? 0 : LivingCharacterMotion.blinkWeight(
                at: abs(now.truncatingRemainder(dividingBy: 3600)),
                schedule: activeTraits.blink
            ))
            let mouth = mouthOverride ?? (speaking ? (paused ? 0.52 : LivingCharacterMotion.mouthAperture(
                speaking: true,
                speechLevel: speechLevel,
                time: now,
                seed: activeTraits.hash,
                reduceMotion: reduceMotion
            )) : 0)

            Canvas(opaque: false, colorMode: .linear, rendersAsynchronously: false) { context, canvasSize in
                Self.drawShape(
                    in: &context,
                    size: canvasSize,
                    traits: activeTraits,
                    isDark: colorScheme == .dark,
                    look: look,
                    blink: blink,
                    mouthOpen: mouth,
                    speaking: speaking,
                    circularFrame: circularFrame,
                    suppressInternalBorder: false
                )
            }
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }

    /// Exact superellipse + harmonic lobes path matching `outlinePath` in `generated-shape.mjs`.
    public static func outlinePath(
        spec: AgentShapeCatalog.ShapeSpec,
        center: CGPoint,
        radius: CGFloat,
        steps: Int = 120
    ) -> Path {
        let safeExp = max(0.25, spec.exponent)
        let e = 2.0 / safeExp
        let lobes = Double(max(1, spec.lobes))
        var path = Path()
        for i in 0..<steps {
            let theta = (2.0 * Double.pi * Double(i)) / Double(steps)
            let c = cos(theta)
            let s = sin(theta)
            let r = 1.0 + spec.lobeAmplitude * cos(lobes * theta)
            let xUnit = (c >= 0 ? 1.0 : -1.0) * pow(abs(c), e)
            let yUnit = (s >= 0 ? 1.0 : -1.0) * pow(abs(s), e)
            let pt = CGPoint(
                x: center.x + radius * CGFloat(spec.aspect * r * xUnit),
                y: center.y + radius * CGFloat(r * yUnit)
            )
            if i == 0 {
                path.move(to: pt)
            } else {
                path.addLine(to: pt)
            }
        }
        path.closeSubpath()
        return path
    }

    public static func drawShape(
        in context: inout GraphicsContext,
        size: CGSize,
        traits: GeometricActorTraits,
        isDark: Bool,
        look: CGPoint,
        blink: Double,
        mouthOpen: Double,
        speaking: Bool,
        circularFrame: Bool = true,
        suppressInternalBorder: Bool = false
    ) {
        let side = min(size.width, size.height)
        guard side > 1 else { return }
        let center = CGPoint(x: size.width * 0.5, y: size.height * 0.5)
        let baseHex = traits.colour.hexValue
        let baseColor = srgb(baseHex)
        let lightTint = mixColor(baseHex, with: 0xFFFFFF, amount: 0.24)
        let deepTint = mixColor(baseHex, with: 0x0D0B12, amount: 0.22)
        let inkColor = srgb(0x1B1920)

        let shapeRadius: CGFloat
        if circularFrame {
            let ringInset: CGFloat = suppressInternalBorder ? 0.0 : (speaking ? 2.0 : 1.0)
            let circleRect = CGRect(
                x: (size.width - side) * 0.5 + ringInset,
                y: (size.height - side) * 0.5 + ringInset,
                width: side - ringInset * 2,
                height: side - ringInset * 2
            )
            let circlePath = Path(ellipseIn: circleRect)
            let backdrop = isDark
                ? mixColor(baseHex, with: 0x0E0E12, amount: 0.72)
                : mixColor(baseHex, with: 0xFFFFFF, amount: 0.84)
            context.fill(circlePath, with: .color(backdrop))
            shapeRadius = side * 0.37

            if !suppressInternalBorder {
                let border = speaking
                    ? baseColor.opacity(0.90)
                    : (isDark ? Color.white.opacity(0.22) : inkColor.opacity(0.18))
                context.stroke(circlePath, with: .color(border), lineWidth: speaking ? max(1.0, side * 0.055) : max(0.6, side * 0.028))
            }
        } else {
            shapeRadius = side * 0.43
        }

        let bodyPath = outlinePath(spec: traits.shape, center: center, radius: shapeRadius)
        let bodyRect = bodyPath.boundingRect

        // Dimensional fill gradient + subtle top specular bevel
        context.fill(
            bodyPath,
            with: .linearGradient(
                Gradient(colors: [lightTint, baseColor, deepTint]),
                startPoint: CGPoint(x: bodyRect.midX, y: bodyRect.minY),
                endPoint: CGPoint(x: bodyRect.midX, y: bodyRect.maxY)
            )
        )
        context.stroke(
            bodyPath,
            with: .color(isDark ? Color.white.opacity(0.20) : inkColor.opacity(0.20)),
            lineWidth: max(0.75, side * 0.026)
        )

        // Expressive eyes, brows, and mouth (scaled to shapeRadius)
        let R = shapeRadius
        let gazeDx = CGFloat(look.x) * R * 0.14
        let gazeDy = CGFloat(look.y) * R * 0.10
        let strokeW = max(1.0, R * 0.11)
        let eyeY = center.y - R * 0.10
        let eyeSpread = R * 0.28
        let eyeScaleY = CGFloat(max(0.08, 1.0 - blink))

        if blink >= 0.78 {
            for sign: CGFloat in [-1, 1] {
                let ex = center.x + sign * eyeSpread + gazeDx * 0.5
                var lid = Path()
                lid.move(to: CGPoint(x: ex - R * 0.12, y: eyeY))
                lid.addQuadCurve(
                    to: CGPoint(x: ex + R * 0.12, y: eyeY),
                    control: CGPoint(x: ex, y: eyeY + R * 0.09)
                )
                context.stroke(lid, with: .color(inkColor), style: StrokeStyle(lineWidth: strokeW, lineCap: .round))
            }
        } else {
            for sign: CGFloat in [-1, 1] {
                let ex = center.x + sign * eyeSpread + gazeDx
                let ey = eyeY + gazeDy
                let erx = R * 0.115
                let ery = max(1.0, R * 0.155 * eyeScaleY)
                let eyeRect = CGRect(x: ex - erx, y: ey - ery, width: erx * 2, height: ery * 2)
                context.fill(Path(ellipseIn: eyeRect), with: .color(inkColor))
                if blink < 0.45 && side >= 20 {
                    let clR = max(0.75, R * 0.042)
                    let clRect = CGRect(
                        x: ex - erx * 0.30 - clR,
                        y: ey - ery * 0.35 - clR,
                        width: clR * 2,
                        height: clR * 2
                    )
                    context.fill(Path(ellipseIn: clRect), with: .color(.white.opacity(0.92)))
                }
            }
        }

        // Subtle arched brows
        let browY = center.y - R * 0.35 + gazeDy * 0.45
        for sign: CGFloat in [-1, 1] {
            let bx = center.x + sign * eyeSpread + gazeDx * 0.45
            var brow = Path()
            brow.move(to: CGPoint(x: bx - R * 0.11, y: browY))
            brow.addQuadCurve(
                to: CGPoint(x: bx + R * 0.11, y: browY),
                control: CGPoint(x: bx, y: browY - R * 0.05)
            )
            context.stroke(brow, with: .color(inkColor.opacity(0.82)), style: StrokeStyle(lineWidth: strokeW * 0.82, lineCap: .round))
        }

        // Mouth (lip-sync open oval when speaking, warm friendly curve at rest)
        let mouthY = center.y + R * 0.25 + gazeDy * 0.3
        let mouthHalf = R * 0.20
        if mouthOpen > 0.05 {
            let mRx = mouthHalf * CGFloat(0.65 + 0.35 * mouthOpen)
            let mRy = R * CGFloat(0.055 + 0.145 * mouthOpen)
            let mouthRect = CGRect(x: center.x + gazeDx * 0.35 - mRx, y: mouthY - mRy, width: mRx * 2, height: mRy * 2)
            context.fill(Path(ellipseIn: mouthRect), with: .color(inkColor))
        } else {
            var smile = Path()
            smile.move(to: CGPoint(x: center.x + gazeDx * 0.35 - mouthHalf, y: mouthY))
            smile.addQuadCurve(
                to: CGPoint(x: center.x + gazeDx * 0.35 + mouthHalf, y: mouthY),
                control: CGPoint(x: center.x + gazeDx * 0.35, y: mouthY + R * 0.13)
            )
            context.stroke(smile, with: .color(inkColor), style: StrokeStyle(lineWidth: strokeW, lineCap: .round))
        }
    }

    private static func srgb(_ hex: UInt32, opacity: Double = 1.0) -> Color {
        Color(
            .sRGB,
            red: Double((hex >> 16) & 0xFF) / 255.0,
            green: Double((hex >> 8) & 0xFF) / 255.0,
            blue: Double(hex & 0xFF) / 255.0,
            opacity: opacity
        )
    }

    private static func mixColor(_ hexA: UInt32, with hexB: UInt32, amount t: Double) -> Color {
        let clamped = min(1, max(0, t))
        let rA = Double((hexA >> 16) & 0xFF) / 255.0
        let gA = Double((hexA >> 8) & 0xFF) / 255.0
        let bA = Double(hexA & 0xFF) / 255.0
        let rB = Double((hexB >> 16) & 0xFF) / 255.0
        let gB = Double((hexB >> 8) & 0xFF) / 255.0
        let bB = Double(hexB & 0xFF) / 255.0
        return Color(
            .sRGB,
            red: rA + (rB - rA) * clamped,
            green: gA + (gB - gA) * clamped,
            blue: bA + (bB - bA) * clamped,
            opacity: 1.0
        )
    }
}
