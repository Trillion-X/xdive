import AppKit
import CoreGraphics
import SwiftUI

/// All twelve expressive eye emotions from Kliourr's Globs specification
/// (`Trillion-X/tool-registry/tools/show-an-ai-as-a-living-face/show/globs/globs.js` + 12 Nimbus SVGs).
public enum GlobEmotion: String, CaseIterable, Identifiable, Sendable, Equatable {
    case neutral
    case happy
    case laughing
    case love
    case wink
    case surprised
    case confused
    case suspicious
    case sleepy
    case sad
    case worried
    case angry

    public var id: String { rawValue }

    public var label: String {
        rawValue.capitalized
    }

    public var pose: GlobFacePose {
        let smile = GlobEyePose(length: 1.0, thick: 0.26, angle: 0, bend: 0.62, heart: 0, dx: 0, dy: 0.06, lookX: 0, lookY: 0)
        switch self {
        case .neutral:
            return GlobFacePose()
        case .happy:
            return GlobFacePose(y: -0.05, gaze: 0.6, left: smile, right: smile)
        case .laughing:
            let e = GlobEyePose(length: 1.0, thick: 0.26, angle: 90, bend: -1.0)
            return GlobFacePose(spacing: 1.04, y: -0.03, gaze: 0.4, bob: 0.05, left: e, right: e)
        case .love:
            let e = GlobEyePose(heart: 1.0, dy: -0.02)
            return GlobFacePose(left: e, right: e)
        case .wink:
            return GlobFacePose(roll: -5, left: GlobEyePose(), right: smile)
        case .surprised:
            let e = GlobEyePose(length: 0, thick: 1.02)
            return GlobFacePose(spacing: 1.06, y: -0.1, left: e, right: e)
        case .confused:
            let l = GlobEyePose(length: 1.1, dy: -0.14, lookX: -0.2, lookY: -0.4)
            let r = GlobEyePose(length: 0.72, thick: 0.28, angle: -12, dy: 0.12)
            return GlobFacePose(roll: -6, gaze: 0.6, left: l, right: r)
        case .suspicious:
            let l = GlobEyePose(length: 0.5, thick: 0.42, angle: 0, lookX: 0.7)
            let r = GlobEyePose(length: 0.5, thick: 0.34, angle: 0, lookX: 0.7)
            return GlobFacePose(gaze: 0.4, left: l, right: r)
        case .sleepy:
            let e = GlobEyePose(length: 0.96, thick: 0.24, angle: 0, bend: -0.4, dy: 0.12, lookY: 0.2)
            return GlobFacePose(y: 0.04, gaze: 0.3, left: e, right: e)
        case .sad:
            let e = GlobEyePose(length: 0.62, thick: 0.34, angle: 24, bend: -0.12, dy: 0.14, lookY: 0.35)
            return GlobFacePose(y: 0.04, gaze: 0.7, left: e, right: e)
        case .worried:
            let e = GlobEyePose(length: 0.36, thick: 0.5, angle: 76, dy: -0.06, lookX: -0.35, lookY: -0.4)
            return GlobFacePose(spacing: 1.04, gaze: 0.55, left: e, right: e)
        case .angry:
            let e = GlobEyePose(length: 0.62, thick: 0.4, angle: -26, dy: 0.02)
            return GlobFacePose(spacing: 0.9, left: e, right: e)
        }
    }
}

/// Parametric capsule-to-heart eye pose in `r` eye units (right eye frame; left eye is mirrored).
public struct GlobEyePose: Sendable, Equatable {
    public var length: Double
    public var thick: Double
    public var angle: Double
    public var bend: Double
    public var heart: Double
    public var dx: Double
    public var dy: Double
    public var lookX: Double
    public var lookY: Double

    public init(
        length: Double = 0.9,
        thick: Double = 0.64,
        angle: Double = 90,
        bend: Double = 0,
        heart: Double = 0,
        dx: Double = 0,
        dy: Double = 0,
        lookX: Double = 0,
        lookY: Double = 0
    ) {
        self.length = length
        self.thick = thick
        self.angle = angle
        self.bend = bend
        self.heart = heart
        self.dx = dx
        self.dy = dy
        self.lookX = lookX
        self.lookY = lookY
    }
}

/// Complete face rig pose matching `EMOTIONS` in `show/globs/globs.js`.
public struct GlobFacePose: Sendable, Equatable {
    public var spacing: Double
    public var y: Double
    public var roll: Double
    public var gaze: Double
    public var bob: Double
    public var left: GlobEyePose
    public var right: GlobEyePose

    public init(
        spacing: Double = 1.0,
        y: Double = 0.0,
        roll: Double = 0.0,
        gaze: Double = 1.0,
        bob: Double = 0.0,
        left: GlobEyePose = GlobEyePose(),
        right: GlobEyePose = GlobEyePose()
    ) {
        self.spacing = spacing
        self.y = y
        self.roll = roll
        self.gaze = gaze
        self.bob = bob
        self.left = left
        self.right = right
    }
}

/// Canonical 256x256 hull circle node (`sign = +1` outward, `-1` inward fillet notch).
public struct GlobHullNode: Sendable, Equatable {
    public let x: Double
    public let y: Double
    public let r: Double
    public let sign: Double

    public init(_ x: Double, _ y: Double, _ r: Double, _ sign: Double = 1.0) {
        self.x = x
        self.y = y
        self.r = r
        self.sign = sign
    }
}

/// Authentic organic soft-blob Globs silhouettes from `show/globs/globs.js` (canonical 256x256 box).
public enum GlobCharacterKind: String, CaseIterable, Identifiable, Sendable, Equatable {
    case nimbus
    case peak
    case orb
    case pill
    case clover
    case hex
    case ember
    case boo
    case tile
    case lime
    case cub
    case drip
    case pup
    case zorp
    case waddle
    case bolt

    public var id: String { rawValue }
    public var displayName: String { rawValue.capitalized }

    /// Canonical base fill color from `GLOBS` in `show/globs/globs.js`.
    public var defaultHex: UInt32 {
        switch self {
        case .nimbus: return 0xFF6A1A
        case .drip:   return 0x8E939B
        case .peak:   return 0x3D8BFF
        case .orb:    return 0x8C6CFF
        case .pill:   return 0x1FBF6A
        case .clover: return 0xA8ECC8
        case .hex:    return 0xFFD21F
        case .ember:  return 0xEF3340
        case .boo:    return 0xE04AA8
        case .tile:   return 0x1FB5C6
        case .lime:   return 0xA9DC3F
        case .cub:    return 0xC86AE6
        case .pup:    return 0xC2B4A6
        case .zorp:   return 0x5FD35A
        case .waddle: return 0xA9D4FF
        case .bolt:   return 0xC9CED6
        }
    }

    /// Face center `(x, y)` in canonical 256x256 coordinates. Every Glob shares `r = 24, d = 54` (Rule 0).
    public var faceCenter: CGPoint {
        switch self {
        case .nimbus: return CGPoint(x: 128, y: 162)
        case .drip:   return CGPoint(x: 121, y: 150.1)
        case .peak:   return CGPoint(x: 128, y: 169.8)
        case .orb:    return CGPoint(x: 128, y: 142)
        case .pill:   return CGPoint(x: 128, y: 167)
        case .clover: return CGPoint(x: 128, y: 150)
        case .hex:    return CGPoint(x: 128, y: 150.3)
        case .ember:  return CGPoint(x: 128, y: 162)
        case .boo:    return CGPoint(x: 128, y: 150)
        case .tile:   return CGPoint(x: 128, y: 146)
        case .lime:   return CGPoint(x: 126, y: 136)
        case .cub:    return CGPoint(x: 128, y: 162)
        case .pup:    return CGPoint(x: 128, y: 162)
        case .zorp:   return CGPoint(x: 128, y: 124)
        case .waddle: return CGPoint(x: 128, y: 140)
        case .bolt:   return CGPoint(x: 128, y: 155)
        }
    }

    /// Visual center `(x, y)` used for balanced framing inside circular avatars.
    public var framingCenter: CGPoint {
        switch self {
        case .nimbus: return CGPoint(x: 128, y: 148)
        case .drip:   return CGPoint(x: 130, y: 136)
        case .peak:   return CGPoint(x: 128, y: 148)
        case .orb:    return CGPoint(x: 128, y: 148)
        case .pill:   return CGPoint(x: 128, y: 169)
        case .clover: return CGPoint(x: 128, y: 150)
        case .hex:    return CGPoint(x: 128, y: 147.5)
        case .ember:  return CGPoint(x: 128, y: 158)
        case .boo:    return CGPoint(x: 128, y: 148)
        case .tile:   return CGPoint(x: 128, y: 148)
        case .lime:   return CGPoint(x: 128, y: 146)
        case .cub:    return CGPoint(x: 128, y: 145)
        case .pup:    return CGPoint(x: 128, y: 152)
        case .zorp:   return CGPoint(x: 128, y: 130)
        case .waddle: return CGPoint(x: 128, y: 142)
        case .bolt:   return CGPoint(x: 128, y: 142)
        }
    }

    /// Approximate diameter in 256-unit space for optimal circular framing.
    public var framingSpan: Double {
        switch self {
        case .pill:   return 214
        case .zorp:   return 196
        case .bolt:   return 192
        case .pup:    return 194
        case .waddle: return 190
        case .drip:   return 190
        default:      return 184
        }
    }
}

/// Deterministic Globs traits derived from `actorId` via FNV-1a 32-bit hash.
public struct GlobCharacterTraits: Sendable, Equatable {
    public let actorId: String
    public let hash: UInt32
    public let kind: GlobCharacterKind
    public let bodyHex: UInt32
    public let blink: LivingCharacterTraits.BlinkSchedule

    public static func forActor(_ id: String) -> GlobCharacterTraits {
        let trimmed = id.trimmingCharacters(in: .whitespacesAndNewlines)
        let key = trimmed.isEmpty ? "xdive" : trimmed
        let h = LivingCharacterTraits.fnv1a32(key)
        let kinds = GlobCharacterKind.allCases
        let kind = kinds[Int((h >> 19) % UInt32(kinds.count))]
        let baseTraits = LivingCharacterTraits.forActor(key)
        let safeHex = GlobsGeometry.legibleHex(kind.defaultHex)
        return GlobCharacterTraits(
            actorId: key,
            hash: h,
            kind: kind,
            bodyHex: safeHex,
            blink: baseTraits.blink
        )
    }

    public var staticPreviewGaze: CGPoint {
        let sx = Double(Int((hash >> 4) & 0x07) - 3) / 11.0
        let sy = Double(Int((hash >> 9) & 0x03) - 1) / 14.0
        return LivingCharacterMotion.clampedGaze(x: sx, y: sy)
    }
}

/// Pure mathematical geometry & color legibility engine matching `show/globs/globs.js`.
public enum GlobsGeometry {
    public static let tile: Double = 256.0
    public static let baseline: Double = 220.0
    public static let eyeUnitR: Double = 24.0
    public static let eyeSpacingD: Double = 54.0
    public static let inkHex: UInt32 = 0x0A0A0A
    public static let minContrast: Double = 3.0

    private static let travelX: Double = 0.38
    private static let travelY: Double = 0.26
    private static let samplesCount: Int = 48

    // MARK: - WCAG Contrast & Color Legibility

    private static func rgbComponents(_ hex: UInt32) -> (Double, Double, Double) {
        (
            Double((hex >> 16) & 0xFF) / 255.0,
            Double((hex >> 8) & 0xFF) / 255.0,
            Double(hex & 0xFF) / 255.0
        )
    }

    private static func linearize(_ v: Double) -> Double {
        v <= 0.03928 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4)
    }

    public static func relativeLuminance(_ hex: UInt32) -> Double {
        let (r, g, b) = rgbComponents(hex)
        return 0.2126 * linearize(r) + 0.7152 * linearize(g) + 0.0722 * linearize(b)
    }

    public static func contrastRatio(_ a: UInt32, _ b: UInt32) -> Double {
        let la = relativeLuminance(a)
        let lb = relativeLuminance(b)
        let hi = max(la, lb)
        let lo = min(la, lb)
        return (hi + 0.05) / (lo + 0.05)
    }

    /// Returns `hex` if black eyes (`#0A0A0A`) clear WCAG 3:1 contrast on it;
    /// otherwise returns the nearest lighter tint that clears 3:1.
    public static func legibleHex(_ hex: UInt32) -> UInt32 {
        if contrastRatio(inkHex, hex) >= minContrast {
            return hex
        }
        let (r, g, b) = rgbComponents(hex)
        for step in 1...50 {
            let t = Double(step) * 0.02
            let nr = UInt32(round((r + (1.0 - r) * t) * 255.0))
            let ng = UInt32(round((g + (1.0 - g) * t) * 255.0))
            let nb = UInt32(round((b + (1.0 - b) * t) * 255.0))
            let candidate = (nr << 16) | (ng << 8) | nb
            if contrastRatio(inkHex, candidate) >= minContrast {
                return candidate
            }
        }
        return 0xFFFFFF
    }

    /// Soft gradient color pair (gentle top-left sunlit highlight -> subtle bottom-right shade)
    /// that preserves WCAG >= 3:1 eye contrast and Kliourr's vibrant color identity.
    public static func softBodyGradientColors(_ hex: UInt32) -> (top: Color, mid: Color, bottom: Color) {
        let safe = legibleHex(hex)
        let (r, g, b) = rgbComponents(safe)
        let top = Color(.sRGB,
                        red: min(1.0, r + (1.0 - r) * 0.14),
                        green: min(1.0, g + (1.0 - g) * 0.14),
                        blue: min(1.0, b + (1.0 - b) * 0.14),
                        opacity: 1.0)
        let mid = Color(.sRGB, red: r, green: g, blue: b, opacity: 1.0)
        let bottom = Color(.sRGB,
                           red: max(0.0, r * 0.90),
                           green: max(0.0, g * 0.90),
                           blue: max(0.0, b * 0.90),
                           opacity: 1.0)
        return (top, mid, bottom)
    }

    /// Soft circular framing backdrop tint harmonizing with the Glob's silhouette in Light and Dark mode.
    public static func circularBackdropColor(_ hex: UInt32, isDark: Bool) -> Color {
        let (r, g, b) = rgbComponents(legibleHex(hex))
        if isDark {
            return Color(.sRGB,
                         red: 0.12 + r * 0.14,
                         green: 0.12 + g * 0.14,
                         blue: 0.14 + b * 0.14,
                         opacity: 1.0)
        } else {
            return Color(.sRGB,
                         red: 0.96 - (1.0 - r) * 0.06,
                         green: 0.96 - (1.0 - g) * 0.06,
                         blue: 0.96 - (1.0 - b) * 0.06,
                         opacity: 1.0)
        }
    }

    // MARK: - Hull Tangent Builder (exact port of `hullPath` in show/globs/globs.js)

    public static func hullPath(_ nodes: [GlobHullNode]) -> Path {
        guard nodes.count >= 2 else { return Path() }

        func signedRadius(_ c: GlobHullNode) -> Double { c.r * c.sign }

        func tangent(_ a: GlobHullNode, _ b: GlobHullNode) -> (CGPoint, CGPoint) {
            let dx = b.x - a.x
            let dy = b.y - a.y
            let dist = max(1e-6, hypot(dx, dy))
            let ux = dx / dist
            let uy = dy / dist
            let ra = signedRadius(a)
            let rb = signedRadius(b)
            let ratio = max(-1.0, min(1.0, (ra - rb) / dist))
            let t = -acos(ratio)
            let ct = cos(t)
            let st = sin(t)
            let nx = ux * ct - uy * st
            let ny = ux * st + uy * ct
            return (
                CGPoint(x: a.x + ra * nx, y: a.y + ra * ny),
                CGPoint(x: b.x + rb * nx, y: b.y + rb * ny)
            )
        }

        var joins: [(CGPoint, CGPoint)] = []
        joins.reserveCapacity(nodes.count)
        for i in 0..<nodes.count {
            joins.append(tangent(nodes[i], nodes[(i + 1) % nodes.count]))
        }

        var path = Path()
        path.move(to: joins[joins.count - 1].1)

        for i in 0..<nodes.count {
            let c = nodes[i]
            let from = joins[(i - 1 + joins.count) % joins.count].1
            let to = joins[i].0
            let a0 = atan2(Double(from.y) - c.y, Double(from.x) - c.x)
            var sweep = atan2(Double(to.y) - c.y, Double(to.x) - c.x) - a0
            if c.sign > 0 {
                while sweep <= 0 { sweep += Double.pi * 2.0 }
            } else {
                while sweep >= 0 { sweep -= Double.pi * 2.0 }
            }
            let segments = max(1, Int(ceil(abs(sweep) / (Double.pi / 2.0) - 1e-9)))
            for seg in 0..<segments {
                let s = a0 + (sweep * Double(seg)) / Double(segments)
                let e = a0 + (sweep * Double(seg + 1)) / Double(segments)
                let h = (4.0 / 3.0) * tan((e - s) / 4.0)
                let R = c.r
                let p0 = CGPoint(x: c.x + R * cos(s), y: c.y + R * sin(s))
                let p3 = CGPoint(x: c.x + R * cos(e), y: c.y + R * sin(e))
                let c1 = CGPoint(x: Double(p0.x) - h * R * sin(s), y: Double(p0.y) + h * R * cos(s))
                let c2 = CGPoint(x: Double(p3.x) + h * R * sin(e), y: Double(p3.y) - h * R * cos(e))
                path.addCurve(to: p3, control1: c1, control2: c2)
            }
            if i < nodes.count - 1 {
                path.addLine(to: joins[i].1)
            }
        }
        path.closeSubpath()
        return path
    }

    // MARK: - Body & Part Paths (Canonical 256x256 Box)

    public struct GlobPartGeometry: Sendable {
        public let path: Path
        public let pivot: CGPoint
        public let swayDegrees: Double
    }

    public static func bodyPath(for kind: GlobCharacterKind) -> Path {
        switch kind {
        case .nimbus:
            return hullPath([
                GlobHullNode(74, 188, 32),
                GlobHullNode(44, 155.8, 12, -1),
                GlobHullNode(90, 142, 36),
                GlobHullNode(89.2, 94, 12, -1),
                GlobHullNode(140, 122, 46),
                GlobHullNode(195.8, 106.1, 12, -1),
                GlobHullNode(182, 150, 34),
                GlobHullNode(217.6, 172.3, 8, -1),
                GlobHullNode(184, 190, 30),
            ])
        case .drip:
            return hullPath([
                GlobHullNode(153.6, 52.2, 15.1),
                GlobHullNode(128, 150.1, 69.9),
            ])
        case .peak:
            return hullPath([
                GlobHullNode(128, 82.4, 22.3),
                GlobHullNode(191.2, 195.8, 24.2),
                GlobHullNode(64.8, 195.8, 24.2),
            ])
        case .orb:
            return Path(ellipseIn: CGRect(x: 128 - 72, y: 148 - 72, width: 144, height: 144))
        case .pill:
            return Path(roundedRect: CGRect(x: 28.6, y: 118.3, width: 198.9, height: 101.7), cornerRadius: 50.8)
        case .clover:
            return hullPath([
                GlobHullNode(96, 118, 38),
                GlobHullNode(128, 77, 14, -1),
                GlobHullNode(160, 118, 38),
                GlobHullNode(201, 150, 14, -1),
                GlobHullNode(160, 182, 38),
                GlobHullNode(128, 223, 14, -1),
                GlobHullNode(96, 182, 38),
                GlobHullNode(55, 150, 14, -1),
            ])
        case .hex:
            return hullPath([
                GlobHullNode(194.4, 147.5, 14.9),
                GlobHullNode(161.2, 205.1, 14.9),
                GlobHullNode(94.8, 205.1, 14.9),
                GlobHullNode(61.6, 147.5, 14.9),
                GlobHullNode(94.8, 90, 14.9),
                GlobHullNode(161.2, 90, 14.9),
            ])
        case .ember:
            return hullPath([
                GlobHullNode(88, 170, 50),
                GlobHullNode(116.7, 97.5, 28, -1),
                GlobHullNode(168, 164, 56),
            ])
        case .boo:
            return hullPath([
                GlobHullNode(128, 138, 62),
                GlobHullNode(168, 200, 20),
                GlobHullNode(148, 218.1, 7, -1),
                GlobHullNode(128, 200, 20),
                GlobHullNode(108, 218.1, 7, -1),
                GlobHullNode(88, 200, 20),
            ])
        case .tile:
            return Path(roundedRect: CGRect(x: 56, y: 76, width: 144, height: 144), cornerRadius: 44)
        case .lime:
            return hullPath([
                GlobHullNode(90, 120.4, 42.4),
                GlobHullNode(122.6, 75.9, 12.7, -1),
                GlobHullNode(166, 116.3, 46.6),
                GlobHullNode(144, 203, 17),
            ])
        case .cub:
            return hullPath([
                GlobHullNode(74, 96, 26),
                GlobHullNode(105.6, 83.5, 8, -1),
                GlobHullNode(128, 154, 66),
                GlobHullNode(150.4, 83.5, 8, -1),
                GlobHullNode(182, 96, 26),
                GlobHullNode(196.8, 126.6, 8, -1),
                GlobHullNode(128, 154, 66),
                GlobHullNode(59.2, 126.6, 8, -1),
            ])
        case .pup:
            return Path(ellipseIn: CGRect(x: 128 - 64, y: 156 - 64, width: 128, height: 128))
        case .zorp:
            return hullPath([
                GlobHullNode(128, 118, 70),
                GlobHullNode(128, 198, 22),
            ])
        case .waddle:
            return Path(ellipseIn: CGRect(x: 128 - 66, y: 142 - 78, width: 132, height: 156))
        case .bolt:
            return Path(roundedRect: CGRect(x: 56.6, y: 94, width: 142.9, height: 126), cornerRadius: 32)
        }
    }

    /// Optional trailing/secondary parts (floppy ears, antennae, flippers, robot bolts) rendered behind the body.
    public static func partGeometries(for kind: GlobCharacterKind) -> [GlobPartGeometry] {
        switch kind {
        case .pup:
            return [
                GlobPartGeometry(
                    path: hullPath([GlobHullNode(84, 110, 16), GlobHullNode(54, 176, 20)]),
                    pivot: CGPoint(x: 90, y: 116),
                    swayDegrees: 5
                ),
                GlobPartGeometry(
                    path: hullPath([GlobHullNode(202, 176, 20), GlobHullNode(172, 110, 16)]),
                    pivot: CGPoint(x: 166, y: 116),
                    swayDegrees: 5
                ),
            ]
        case .zorp:
            func antennaPath(base: CGPoint, stalkCenter: CGPoint, rotDeg: Double, tip: CGPoint) -> Path {
                var p = Path()
                p.addEllipse(in: CGRect(x: base.x - 10, y: base.y - 10, width: 20, height: 20))
                let stalk = Path(ellipseIn: CGRect(x: -4, y: -24, width: 8, height: 48))
                    .applying(CGAffineTransform(rotationAngle: rotDeg * Double.pi / 180.0))
                    .applying(CGAffineTransform(translationX: stalkCenter.x, y: stalkCenter.y))
                p.addPath(stalk)
                p.addEllipse(in: CGRect(x: tip.x - 8, y: tip.y - 8, width: 16, height: 16))
                return p
            }
            return [
                GlobPartGeometry(
                    path: antennaPath(base: CGPoint(x: 110, y: 86), stalkCenter: CGPoint(x: 100, y: 63), rotDeg: -22, tip: CGPoint(x: 91, y: 40)),
                    pivot: CGPoint(x: 110, y: 86),
                    swayDegrees: 9
                ),
                GlobPartGeometry(
                    path: antennaPath(base: CGPoint(x: 146, y: 86), stalkCenter: CGPoint(x: 156, y: 63), rotDeg: 22, tip: CGPoint(x: 165, y: 40)),
                    pivot: CGPoint(x: 146, y: 86),
                    swayDegrees: 9
                ),
            ]
        case .waddle:
            return [
                GlobPartGeometry(
                    path: Path(ellipseIn: CGRect(x: 104 - 16, y: 214 - 6, width: 32, height: 12)),
                    pivot: CGPoint(x: 104, y: 210),
                    swayDegrees: 0
                ),
                GlobPartGeometry(
                    path: Path(ellipseIn: CGRect(x: 152 - 16, y: 214 - 6, width: 32, height: 12)),
                    pivot: CGPoint(x: 152, y: 210),
                    swayDegrees: 0
                ),
                GlobPartGeometry(
                    path: hullPath([GlobHullNode(76, 132, 15), GlobHullNode(50, 172, 8)]),
                    pivot: CGPoint(x: 78, y: 134),
                    swayDegrees: 8
                ),
                GlobPartGeometry(
                    path: hullPath([GlobHullNode(206, 172, 8), GlobHullNode(180, 132, 15)]),
                    pivot: CGPoint(x: 178, y: 134),
                    swayDegrees: 8
                ),
            ]
        case .bolt:
            var antenna = Path()
            antenna.addEllipse(in: CGRect(x: 128 - 9.4, y: 60.2 - 9.4, width: 18.8, height: 18.8))
            antenna.addRoundedRect(in: CGRect(x: 125.2, y: 60.2, width: 5.6, height: 43.2), cornerSize: CGSize(width: 2.8, height: 2.8))
            antenna.addEllipse(in: CGRect(x: 128 - 16, y: 105.3 - 16, width: 32, height: 32))
            return [
                GlobPartGeometry(path: antenna, pivot: CGPoint(x: 128, y: 105.3), swayDegrees: 8),
                GlobPartGeometry(
                    path: Path(roundedRect: CGRect(x: 45.3, y: 135.4, width: 18.8, height: 33.8), cornerRadius: 8.5),
                    pivot: CGPoint(x: 60.3, y: 152.3),
                    swayDegrees: 0
                ),
                GlobPartGeometry(
                    path: Path(roundedRect: CGRect(x: 191.9, y: 135.4, width: 18.8, height: 33.8), cornerRadius: 8.5),
                    pivot: CGPoint(x: 195.7, y: 152.3),
                    swayDegrees: 0
                ),
            ]
        default:
            return []
        }
    }

    // MARK: - 48-Sample Capsule <-> Heart Eye Engine (exact port of `eyeShape` in globs.js)

    private static let heartUnitSamples: [(Double, Double)] = {
        let segs: [[(Double, Double)]] = [
            [(0, -0.52), (0.12, -0.98), (1.0, -1.02), (1.0, -0.34)],
            [(1.0, -0.34), (1.0, 0.16), (0.42, 0.52), (0, 0.92)],
        ]
        func bez(_ s: [(Double, Double)], _ t: Double) -> (Double, Double) {
            let u = 1.0 - t
            let x = u * u * u * s[0].0 + 3 * u * u * t * s[1].0 + 3 * u * t * t * s[2].0 + t * t * t * s[3].0
            let y = u * u * u * s[0].1 + 3 * u * u * t * s[1].1 + 3 * u * t * t * s[2].1 + t * t * t * s[3].1
            return (x, y)
        }
        var half: [(Double, Double)] = []
        half.reserveCapacity(401)
        for seg in segs {
            for i in 0..<200 {
                half.append(bez(seg, Double(i) / 200.0))
            }
        }
        half.append((0, 0.92))
        var line = half
        if half.count >= 2 {
            for pt in half.dropLast().reversed().dropLast() {
                line.append((-pt.0, pt.1))
            }
        }
        line.append(line[0])

        var cumLen: [Double] = [0]
        cumLen.reserveCapacity(line.count)
        for i in 1..<line.count {
            cumLen.append(cumLen[i - 1] + hypot(line[i].0 - line[i - 1].0, line[i].1 - line[i - 1].1))
        }
        let total = cumLen.last ?? 1.0
        var out: [(Double, Double)] = []
        out.reserveCapacity(samplesCount)
        var j = 0
        for i in 0..<samplesCount {
            let want = (Double(i) / Double(samplesCount)) * total
            while j + 1 < cumLen.count && cumLen[j + 1] < want {
                j += 1
            }
            let span = max(1e-9, cumLen[min(j + 1, cumLen.count - 1)] - cumLen[j])
            let t = (want - cumLen[j]) / span
            let a = line[j]
            let b = line[min(j + 1, line.count - 1)]
            out.append((a.0 + (b.0 - a.0) * t, a.1 + (b.1 - a.1) * t + 0.04))
        }
        return out
    }()

    public static func capsuleSamples(eye e: GlobEyePose, r: Double = eyeUnitR, mirror: Bool) -> [(Double, Double)] {
        let L = max(0.0, e.length) * r
        let T = max(0.05, e.thick) * r
        let most = L > 1e-6 ? L / (4.0 * 0.55 * T) : 0.0
        let clampedBend = max(-1.0, min(1.0, e.bend))
        let bend = (clampedBend < 0 ? -1.0 : (clampedBend > 0 ? 1.0 : 0.0)) * min(abs(clampedBend), most)
        let h = (bend * L) / 2.0
        let rad = e.angle * Double.pi / 180.0
        let ca = cos(rad)
        let sa = sin(rad)

        func at(_ s: Double) -> (Double, Double) {
            (-L / 2.0 + L * s, -2.0 * h * 2.0 * s * (1.0 - s))
        }
        func tangent(_ s: Double) -> (Double, Double) {
            let dx = L
            let dy = -4.0 * h * (1.0 - 2.0 * s)
            let len = hypot(dx, dy)
            return len < 1e-6 ? (1.0, 0.0) : (dx / len, dy / len)
        }
        func sidePt(_ s: Double, _ k: Double) -> (Double, Double) {
            let p = at(s)
            let t = tangent(s)
            return (p.0 + t.1 * k * (T / 2.0), p.1 - t.0 * k * (T / 2.0))
        }
        func capPt(_ s: Double, _ from: Double, _ i: Int, _ count: Int) -> (Double, Double) {
            let p = at(s)
            let t = tangent(s)
            let base = atan2(-t.0, t.1) + from
            let q = base + (Double.pi * Double(i + 1)) / Double(count + 1)
            return (p.0 + cos(q) * (T / 2.0), p.1 + sin(q) * (T / 2.0))
        }

        let sideCount = 14
        let capCount = 10
        var pts: [(Double, Double)] = []
        pts.reserveCapacity(samplesCount)
        for i in 0..<sideCount {
            pts.append(sidePt(Double(i) / Double(sideCount - 1), 1.0))
        }
        for i in 0..<capCount {
            pts.append(capPt(1.0, 0.0, i, capCount))
        }
        for i in stride(from: sideCount - 1, through: 0, by: -1) {
            pts.append(sidePt(Double(i) / Double(sideCount - 1), -1.0))
        }
        for i in 0..<capCount {
            pts.append(capPt(0.0, Double.pi, i, capCount))
        }

        var out = pts.map { (x, y) in (x * ca - y * sa, x * sa + y * ca) }
        if mirror {
            out = out.map { (-$0.0, $0.1) }.reversed()
        }
        var topIdx = 0
        for i in 1..<out.count where out[i].1 < out[topIdx].1 {
            topIdx = i
        }
        return Array(out[topIdx...]) + Array(out[..<topIdx])
    }

    /// Catmull-Rom closed Bézier path for one eye (capsule morphed smoothly into a heart by `eye.heart`).
    public static func eyePath(
        cx: Double,
        cy: Double,
        eye e: GlobEyePose,
        r: Double = eyeUnitR,
        mirror: Bool,
        sx: Double = 1.0,
        sy: Double = 1.0,
        ax: Double? = nil
    ) -> Path {
        let anchorX = ax ?? cx
        let heart = max(0.0, min(1.0, e.heart))
        let heartSize = 0.62 * r
        let cap = capsuleSamples(eye: e, r: r, mirror: mirror)
        let pts: [CGPoint] = zip(cap, heartUnitSamples).map { c, hPt in
            let mx = c.0 + (hPt.0 * heartSize - c.0) * heart
            let my = c.1 + (hPt.1 * heartSize - c.1) * heart
            return CGPoint(
                x: anchorX + (cx + mx - anchorX) * sx,
                y: cy + my * sy
            )
        }
        let n = pts.count
        guard n >= 3 else { return Path() }
        var path = Path()
        path.move(to: pts[0])
        for i in 0..<n {
            let p0 = pts[(i - 1 + n) % n]
            let p1 = pts[i]
            let p2 = pts[(i + 1) % n]
            let p3 = pts[(i + 2) % n]
            let c1 = CGPoint(x: p1.x + (p2.x - p0.x) / 6.0, y: p1.y + (p2.y - p0.y) / 6.0)
            let c2 = CGPoint(x: p2.x - (p3.x - p1.x) / 6.0, y: p2.y - (p3.y - p1.y) / 6.0)
            path.addCurve(to: p2, control1: c1, control2: c2)
        }
        path.closeSubpath()
        return path
    }

    /// Smoothstep blink squash matching `globs.js` (`bs = 1 - 0.88 * b^2 * (3 - 2b)`).
    public static func blinkScaleY(for blink: Double) -> Double {
        let b = max(0.0, min(1.0, blink.isFinite ? blink : 0.0))
        return 1.0 - 0.88 * b * b * (3.0 - 2.0 * b)
    }

    /// Computes both left and right eye paths with spherical ball-turn perspective & blink squash.
    public static func resolvedEyes(
        kind: GlobCharacterKind,
        pose: GlobFacePose,
        look: CGPoint,
        blink: Double
    ) -> (left: Path, right: Path, glanceOffset: CGPoint) {
        let r = eyeUnitR
        let d = eyeSpacingD
        let faceX = Double(kind.faceCenter.x)
        let faceY = Double(kind.faceCenter.y)
        let g = max(0.0, min(1.0, pose.gaze))
        let lx = max(-1.0, min(1.0, Double(look.x))) * g
        let ly = max(-1.0, min(1.0, Double(look.y))) * g
        let mag = max(1.0, hypot(lx, ly))
        let ux = lx / mag
        let uy = ly / mag

        // Bounded gaze offset inside every Glob silhouette so eyes never clip the outer rim.
        let reachX = r * 0.92
        let reachY = r * 0.62
        let gx = lx * reachX
        let gy = ly * reachY
        let bs = blinkScaleY(for: blink)

        func buildEye(side: Double) -> Path {
            let e = side < 0 ? pose.left : pose.right
            let elx = max(-1.0, min(1.0, e.lookX))
            let ely = max(-1.0, min(1.0, e.lookY))
            let rx = faceX + (side * d * pose.spacing) / 2.0 + side * e.dx * r + elx * travelX * r
            let cy = faceY + pose.y * r + e.dy * r + ely * travelY * r

            // Spherical ball turn (narrow leading eye against outer edge, widen/converge trailing eye).
            let lead = max(0.0, side * ux)
            let trail = max(0.0, -side * ux)
            let sx = 1.0 - 0.36 * pow(lead, 1.4) + 0.08 * trail
            let sy = (1.0 - 0.16 * pow(abs(uy), 1.4)) * bs
            let cx = rx - side * ((d * pose.spacing) / 2.0) * 0.12 * trail + gx
            let finalCy = cy + gy

            let mirror = side < 0
            let edgeOffset: Double
            if lead > 0 {
                let rawSamples = capsuleSamples(eye: e, r: r, mirror: mirror)
                let maxEdge = rawSamples.map { side * $0.0 }.max() ?? 0.0
                edgeOffset = side * maxEdge
            } else {
                edgeOffset = 0.0
            }

            return eyePath(
                cx: cx,
                cy: finalCy,
                eye: e,
                r: r,
                mirror: mirror,
                sx: sx,
                sy: sy,
                ax: cx + edgeOffset
            )
        }

        return (buildEye(side: -1.0), buildEye(side: 1.0), CGPoint(x: gx, y: gy))
    }
}

/// Zero-overhead AppKit anchor for standalone `GlobsAvatarView` cursor tracking.
private final class GlobWindowAnchor {
    weak var view: NSView?

    @MainActor
    func screenCenter() -> CGPoint? {
        guard let view, let window = view.window else { return nil }
        let inWindow = view.convert(view.bounds, to: nil)
        let onScreen = window.convertToScreen(inWindow)
        return CGPoint(x: onScreen.midX, y: onScreen.midY)
    }
}

private struct GlobAnchorRepresentable: NSViewRepresentable {
    let anchor: GlobWindowAnchor
    func makeNSView(context: Context) -> NSView {
        let v = NSView(frame: .zero)
        v.wantsLayer = false
        anchor.view = v
        return v
    }
    func updateNSView(_ nsView: NSView, context: Context) {
        anchor.view = nsView
    }
}

/// Dedicated native SwiftUI renderer for organic soft-blob **Globs** characters (Avatar Style #2).
/// Supports exact Kliourr fluid silhouettes, soft luminosity gradients, cursor-tracking eyes,
/// natural periodic blinking, idle breathing, and syllable speech lip-sync.
public struct GlobsAvatarView: View {
    public let actorId: String
    public let kindOverride: GlobCharacterKind?
    public let emotion: GlobEmotion
    public let size: CGFloat
    public let speaking: Bool
    public let speechLevel: Double
    public let circularFrame: Bool
    public let lookOverride: CGPoint?
    public let blinkOverride: Double?
    public let mouthOverride: Double?

    @ViewState private var anchor = GlobWindowAnchor()
    @ViewState private var gazeSmoother = LivingGazeSmoother()
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.livingAvatarStatic) private var staticShot

    public init(
        actorId: String = "nimbus",
        kindOverride: GlobCharacterKind? = nil,
        emotion: GlobEmotion = .neutral,
        size: CGFloat = 44,
        speaking: Bool = false,
        speechLevel: Double = 0,
        circularFrame: Bool = false,
        lookOverride: CGPoint? = nil,
        blinkOverride: Double? = nil,
        mouthOverride: Double? = nil
    ) {
        self.actorId = actorId
        self.kindOverride = kindOverride
        self.emotion = emotion
        self.size = size
        self.speaking = speaking
        self.speechLevel = speechLevel
        self.circularFrame = circularFrame
        self.lookOverride = lookOverride
        self.blinkOverride = blinkOverride
        self.mouthOverride = mouthOverride
    }

    public var resolvedTraits: GlobCharacterTraits {
        let base = GlobCharacterTraits.forActor(actorId)
        guard let kindOverride else { return base }
        return GlobCharacterTraits(
            actorId: base.actorId,
            hash: base.hash,
            kind: kindOverride,
            bodyHex: GlobsGeometry.legibleHex(kindOverride.defaultHex),
            blink: base.blink
        )
    }

    public var body: some View {
        let paused = reduceMotion || staticShot
        let traits = resolvedTraits

        return TimelineWhileSeen(paused: paused) { date in
            let now = date.timeIntervalSinceReferenceDate
            let gaze = resolvedGaze(traits: traits, now: now, paused: paused)
            let blink = resolvedBlink(traits: traits, now: now, paused: paused)
            let mouth = resolvedMouth(traits: traits, now: now, paused: paused)

            Canvas(opaque: false, colorMode: .linear, rendersAsynchronously: false) { context, canvasSize in
                Self.drawGlob(
                    in: &context,
                    size: canvasSize,
                    traits: traits,
                    emotion: emotion,
                    isDark: colorScheme == .dark,
                    look: gaze,
                    blink: blink,
                    mouthOpen: mouth,
                    speaking: speaking,
                    time: paused ? 0 : now,
                    circularFrame: circularFrame,
                    suppressInternalBorder: false
                )
            }
        }
        .frame(width: size, height: size)
        .background {
            if !staticShot {
                GlobAnchorRepresentable(anchor: anchor)
                    .allowsHitTesting(false)
            }
        }
        .accessibilityHidden(true)
    }

    @MainActor
    private func resolvedGaze(traits: GlobCharacterTraits, now: Double, paused: Bool) -> CGPoint {
        if let override = lookOverride {
            return LivingCharacterMotion.clampedGaze(x: Double(override.x), y: Double(override.y))
        }
        if reduceMotion { return .zero }
        if staticShot { return traits.staticPreviewGaze }
        if paused { return .zero }

        let target: CGPoint
        if let center = anchor.screenCenter() {
            let mouse = NSEvent.mouseLocation
            let dx = Double(mouse.x - center.x)
            let dy = -Double(mouse.y - center.y)
            target = LivingCharacterMotion.gazeFromScreenDelta(dx: dx, dy: dy, radius: 220.0)
        } else {
            let driftX = 0.24 * sin(now * 0.45 + Double(traits.hash & 0xFF) * 0.05)
            let driftY = 0.14 * cos(now * 0.35 + Double((traits.hash >> 8) & 0xFF) * 0.05)
            target = LivingCharacterMotion.clampedGaze(x: driftX, y: driftY)
        }
        return gazeSmoother.sample(target: target, now: now, reduceMotion: reduceMotion)
    }

    private func resolvedBlink(traits: GlobCharacterTraits, now: Double, paused: Bool) -> Double {
        if let override = blinkOverride {
            return LivingCharacterMotion.clamp(override, min: 0, max: 1)
        }
        if reduceMotion || staticShot || paused { return 0 }
        let positiveT = abs(now.truncatingRemainder(dividingBy: 3600.0))
        return LivingCharacterMotion.blinkWeight(at: positiveT, schedule: traits.blink)
    }

    private func resolvedMouth(traits: GlobCharacterTraits, now: Double, paused: Bool) -> Double {
        if let override = mouthOverride {
            return LivingCharacterMotion.clamp(override, min: 0, max: 1)
        }
        if !speaking { return 0 }
        if staticShot { return 0.56 }
        return LivingCharacterMotion.mouthAperture(
            speaking: speaking,
            speechLevel: speechLevel,
            time: paused ? 0 : now,
            seed: traits.hash,
            reduceMotion: reduceMotion
        )
    }

    // MARK: - Unified Vector Canvas Renderer (used by both `GlobsAvatarView` and `LivingActorAvatar`)

    public static func drawGlob(
        in context: inout GraphicsContext,
        size: CGSize,
        traits: GlobCharacterTraits,
        emotion: GlobEmotion = .neutral,
        isDark: Bool,
        look: CGPoint,
        blink: Double,
        mouthOpen: Double,
        speaking: Bool,
        time: Double = 0,
        circularFrame: Bool = true,
        suppressInternalBorder: Bool = false
    ) {
        let side = min(size.width, size.height)
        guard side > 1 else { return }

        let ox = (size.width - side) * 0.5
        let oy = (size.height - side) * 0.5
        let inkColor = Color(.sRGB, red: 0.039, green: 0.039, blue: 0.039, opacity: 1.0)
        let tongueColor = Color(.sRGB, red: 0.85, green: 0.42, blue: 0.42, opacity: 1.0)
        let grad = GlobsGeometry.softBodyGradientColors(traits.bodyHex)

        let ringInset: CGFloat = circularFrame ? (suppressInternalBorder ? 0.0 : (speaking ? side * 0.045 : side * 0.025)) : 0
        let circleRect = CGRect(
            x: ox + ringInset,
            y: oy + ringInset,
            width: side - ringInset * 2,
            height: side - ringInset * 2
        )
        let circlePath = Path(ellipseIn: circleRect)

        if circularFrame {
            if speaking && !suppressInternalBorder {
                let haloAlpha = 0.28 + 0.26 * mouthOpen
                let haloInset = side * 0.012
                context.stroke(
                    Path(ellipseIn: CGRect(x: ox + haloInset, y: oy + haloInset, width: side - haloInset * 2, height: side - haloInset * 2)),
                    with: .color(grad.mid.opacity(haloAlpha)),
                    lineWidth: max(1.2, side * 0.075)
                )
            }
            context.fill(circlePath, with: .color(GlobsGeometry.circularBackdropColor(traits.bodyHex, isDark: isDark)))
        }

        context.drawLayer { layer in
            if circularFrame {
                layer.clip(to: circlePath)
            }

            // Transform canonical 256x256 Glob coordinates into the target frame.
            let kind = traits.kind
            let framingSpan = circularFrame ? kind.framingSpan * 1.12 : kind.framingSpan * 1.06
            let scale = Double(side) / framingSpan
            let fc = kind.framingCenter
            let centerX = Double(ox) + Double(side) * 0.5
            let centerY = Double(oy) + Double(side) * (circularFrame ? 0.52 : 0.50)

            // Gentle organic breathing + gaze lean + joyful speech bounce (pivoted at baseline).
            let phase = Double(traits.hash & 0xFF) * 0.04
            let breathe = time > 0 ? sin((time + phase) * Double.pi * 2.0 * 0.22) * 0.012 : 0.0
            let speechSquash = speaking ? (mouthOpen * 0.048) : 0.0
            let sq = breathe + speechSquash
            let leanDeg = Double(look.x) * 2.2
            let leanDx = Double(look.x) * 3.8
            let leanDy = Double(look.y) * 2.0 - (speaking ? mouthOpen * 3.2 : 0.0)

            let rigOriginX = Double(kind.faceCenter.x)
            let rigOriginY = GlobsGeometry.baseline

            var xform = CGAffineTransform.identity
            xform = xform.translatedBy(x: centerX, y: centerY)
            xform = xform.scaledBy(x: scale, y: scale)
            xform = xform.translatedBy(x: -Double(fc.x), y: -Double(fc.y))
            // Rig pivot transform around baseline (mirrors globs.js rig transform)
            xform = xform.translatedBy(x: rigOriginX + leanDx, y: rigOriginY + leanDy)
            xform = xform.rotated(by: leanDeg * Double.pi / 180.0)
            xform = xform.scaledBy(x: 1.0 + sq * 0.6, y: 1.0 - sq)
            xform = xform.translatedBy(x: -rigOriginX, y: -rigOriginY)

            layer.concatenate(xform)

            let bodyGradient = GraphicsContext.Shading.linearGradient(
                Gradient(stops: [
                    .init(color: grad.top, location: 0.0),
                    .init(color: grad.mid, location: 0.52),
                    .init(color: grad.bottom, location: 1.0),
                ]),
                startPoint: CGPoint(x: 72, y: 56),
                endPoint: CGPoint(x: 196, y: 224)
            )

            // 1. Secondary parts behind the body (floppy ears, antennae, flippers, bolts)
            let parts = GlobsGeometry.partGeometries(for: kind)
            for (idx, part) in parts.enumerated() {
                layer.drawLayer { partLayer in
                    if part.swayDegrees > 0 {
                        let swing = (Double(look.x) * part.swayDegrees * 0.45)
                            + (time > 0 ? sin(time * 1.6 + Double(idx)) * part.swayDegrees * 0.14 : 0)
                        let clamped = max(-part.swayDegrees, min(part.swayDegrees, swing))
                        var px = CGAffineTransform.identity
                        px = px.translatedBy(x: part.pivot.x, y: part.pivot.y)
                        px = px.rotated(by: clamped * Double.pi / 180.0)
                        px = px.translatedBy(x: -part.pivot.x, y: -part.pivot.y)
                        partLayer.concatenate(px)
                    }
                    partLayer.fill(part.path, with: bodyGradient)
                }
            }

            // 2. Main organic soft-blob body silhouette
            let body = GlobsGeometry.bodyPath(for: kind)
            layer.fill(body, with: bodyGradient)

            // Whisper-soft top specular catchlight clipped inside the body for plush sculptural depth
            layer.drawLayer { shineLayer in
                shineLayer.clip(to: body)
                let highlightGradient = GraphicsContext.Shading.radialGradient(
                    Gradient(colors: [Color.white.opacity(0.24), Color.white.opacity(0.0)]),
                    center: CGPoint(x: Double(fc.x) - 20, y: Double(fc.y) - 52),
                    startRadius: 4,
                    endRadius: 88
                )
                shineLayer.fill(body, with: highlightGradient)
            }

            // 3. Living two-eye face rig (exact Kliourr capsule-to-heart morph + spherical gaze + blink)
            let pose = emotion.pose
            let eyes = GlobsGeometry.resolvedEyes(kind: kind, pose: pose, look: look, blink: blink)

            layer.drawLayer { faceLayer in
                if abs(pose.roll) > 0.01 {
                    var rf = CGAffineTransform.identity
                    rf = rf.translatedBy(x: kind.faceCenter.x, y: kind.faceCenter.y)
                    rf = rf.rotated(by: pose.roll * Double.pi / 180.0)
                    rf = rf.translatedBy(x: -kind.faceCenter.x, y: -kind.faceCenter.y)
                    faceLayer.concatenate(rf)
                }
                faceLayer.fill(eyes.left, with: .color(inkColor))
                faceLayer.fill(eyes.right, with: .color(inkColor))

                // 4. Organic syllable speech lip-sync (pure two-eye Kliourr silhouette at rest;
                //    expressive capsule mouth appears only while actively speaking).
                if mouthOpen > 0.05 {
                    let r = GlobsGeometry.eyeUnitR
                    let mx = Double(kind.faceCenter.x) + Double(eyes.glanceOffset.x) * 0.78
                    let my = Double(kind.faceCenter.y) + pose.y * r + r * 1.18 + Double(eyes.glanceOffset.y) * 0.65
                    let mRx = r * (0.28 + 0.16 * mouthOpen)
                    let mRy = r * (0.14 + 0.30 * mouthOpen)
                    let mouthRect = CGRect(x: mx - mRx, y: my - mRy, width: mRx * 2.0, height: mRy * 2.0)
                    let mouthPath = Path(ellipseIn: mouthRect)
                    faceLayer.fill(mouthPath, with: .color(inkColor))

                    if mouthOpen > 0.42 {
                        faceLayer.drawLayer { tongueLayer in
                            tongueLayer.clip(to: mouthPath)
                            let tRx = mRx * 0.72
                            let tRy = mRy * 0.56
                            let tongueRect = CGRect(
                                x: mx - tRx,
                                y: my + mRy * 0.28 - tRy * 0.4,
                                width: tRx * 2.0,
                                height: tRy * 2.0
                            )
                            tongueLayer.fill(Path(ellipseIn: tongueRect), with: .color(tongueColor))
                        }
                    }
                }
            }
        }

        if circularFrame && !suppressInternalBorder {
            let borderColor = speaking
                ? grad.mid.opacity(0.92)
                : (isDark ? Color.white.opacity(0.20) : inkColor.opacity(0.16))
            context.stroke(
                circlePath,
                with: .color(borderColor),
                lineWidth: speaking ? max(1.0, side * 0.055) : max(0.6, side * 0.028)
            )
        }
    }
}
