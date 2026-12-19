import CoreGraphics
import Foundation
import SwiftUI

/// Local availability status of a `.vrm` humanoid asset from `styles.json`.
public enum VrmLocalAssetStatus: Sendable, Equatable {
    case cached(URL)
    case streamViaStage(modelId: String)

    public var isCachedLocally: Bool {
        if case .cached = self { return true }
        return false
    }

    public var statusNote: String {
        switch self {
        case .cached:
            return "Ready locally"
        case .streamViaStage:
            return "Streams via 3D stage"
        }
    }
}

/// Deterministic traits for a 3D VRM avatar backed by `styles.json` (`seed-san`, `vrm1-constraint-twist`, etc.).
public struct VrmActorTraits: Sendable, Equatable {
    public struct Palette: Sendable, Equatable {
        public let backdropLight: UInt32
        public let backdropDark: UInt32
        public let hairPrimary: UInt32
        public let hairHighlight: UInt32
        public let hairShadow: UInt32
        public let outfitPrimary: UInt32
        public let outfitAccent: UInt32
        public let irisHex: UInt32
        public let rimHex: UInt32
    }

    public enum HairStyle: String, CaseIterable, Sendable, Equatable {
        case bob
        case short
        case longWave
        case twinPuff
    }

    public enum Accessory: String, CaseIterable, Sendable, Equatable {
        case none
        case glasses
        case hairpin
        case headphones
    }

    public let actorId: String
    public let hash: UInt32
    public let modelId: String
    public let modelName: String
    public let palette: Palette
    public let paletteIndex: Int
    public let hairStyle: HairStyle
    public let accessory: Accessory
    public let hasBobHair: Bool
    public let blink: LivingCharacterTraits.BlinkSchedule

    public static let seedSanPalette = Palette(
        backdropLight: 0xE2F3F0,
        backdropDark: 0x182B2E,
        hairPrimary: 0x359691,
        hairHighlight: 0x7CE0D3,
        hairShadow: 0x1D5C5C,
        outfitPrimary: 0x263445,
        outfitAccent: 0x52D1B8,
        irisHex: 0x2A8A88,
        rimHex: 0x8EF5E8
    )

    public static let vrm1Palette = Palette(
        backdropLight: 0xE4E9FB,
        backdropDark: 0x1B2138,
        hairPrimary: 0x4A63B8,
        hairHighlight: 0x90AAFF,
        hairShadow: 0x27356E,
        outfitPrimary: 0x2B2F44,
        outfitAccent: 0x7A9BFF,
        irisHex: 0x4360CC,
        rimHex: 0xA8C0FF
    )

    public static let coralStagePalette = Palette(
        backdropLight: 0xF9E8EC,
        backdropDark: 0x301D28,
        hairPrimary: 0xB85A77,
        hairHighlight: 0xF29BB4,
        hairShadow: 0x6E2D45,
        outfitPrimary: 0x33273A,
        outfitAccent: 0xF2849E,
        irisHex: 0xA84569,
        rimHex: 0xFFB8CE
    )

    public static let amberGoldPalette = Palette(
        backdropLight: 0xFBF0D9,
        backdropDark: 0x332716,
        hairPrimary: 0xC9882C,
        hairHighlight: 0xF7CF79,
        hairShadow: 0x784B12,
        outfitPrimary: 0x2F2924,
        outfitAccent: 0xF4B942,
        irisHex: 0xB56E18,
        rimHex: 0xFFE29E
    )

    public static let violetPlumPalette = Palette(
        backdropLight: 0xEFE7FB,
        backdropDark: 0x261B3B,
        hairPrimary: 0x7B56B8,
        hairHighlight: 0xC4A2FF,
        hairShadow: 0x452B75,
        outfitPrimary: 0x29243B,
        outfitAccent: 0xB58CFF,
        irisHex: 0x6D45B5,
        rimHex: 0xD8C2FF
    )

    public static let emeraldSagePalette = Palette(
        backdropLight: 0xE2F4E8,
        backdropDark: 0x172D21,
        hairPrimary: 0x3A8E5B,
        hairHighlight: 0x82DFA6,
        hairShadow: 0x1E5634,
        outfitPrimary: 0x23332C,
        outfitAccent: 0x5AD48A,
        irisHex: 0x2D7E4C,
        rimHex: 0x9FF2BF
    )

    public static let crimsonRubyPalette = Palette(
        backdropLight: 0xFBE6E4,
        backdropDark: 0x341B1E,
        hairPrimary: 0xB64642,
        hairHighlight: 0xF5958E,
        hairShadow: 0x6B2220,
        outfitPrimary: 0x332328,
        outfitAccent: 0xF06A65,
        irisHex: 0xA43734,
        rimHex: 0xFFB3AE
    )

    public static let silverSkyPalette = Palette(
        backdropLight: 0xE7F0FA,
        backdropDark: 0x1B2636,
        hairPrimary: 0x6C82A3,
        hairHighlight: 0xBED4F2,
        hairShadow: 0x3C4D69,
        outfitPrimary: 0x252D3D,
        outfitAccent: 0x7CC5F5,
        irisHex: 0x4D80B8,
        rimHex: 0xB5E2FF
    )

    public static let studioPalettes: [Palette] = [
        seedSanPalette,
        vrm1Palette,
        coralStagePalette,
        amberGoldPalette,
        violetPlumPalette,
        emeraldSagePalette,
        crimsonRubyPalette,
        silverSkyPalette,
    ]

    /// Finalizer avalanche mix over FNV-1a so short/similar actor IDs spread evenly across all trait slots.
    private static func mix32(_ value: UInt32) -> UInt32 {
        var x = value
        x ^= x >> 16
        x = x &* 0x7FEB_352D
        x ^= x >> 15
        x = x &* 0x846C_A68B
        x ^= x >> 16
        return x
    }

    public static func forActor(
        _ id: String,
        registry: AvatarStyleRegistry = .shared,
        modelIdOverride: String? = nil
    ) -> VrmActorTraits {
        let trimmed = id.trimmingCharacters(in: .whitespacesAndNewlines)
        let key = trimmed.isEmpty ? "xdive" : trimmed
        let h = LivingCharacterTraits.fnv1a32(key)
        let mixed = mix32(h)

        let vrmRows = registry.vrmEntries
        let selectedRow: AvatarStyleEntry? = {
            if let override = modelIdOverride?.lowercased(),
               let match = vrmRows.first(where: { $0.id.lowercased() == override }) {
                return match
            }
            if modelIdOverride != nil {
                return nil
            }
            guard !vrmRows.isEmpty else { return nil }
            return vrmRows[Int((mixed >> 24) % UInt32(vrmRows.count))]
        }()

        let modelId = selectedRow?.id ?? (modelIdOverride ?? "seed-san")
        let modelName = selectedRow?.name ?? (modelId == "vrm1-constraint-twist" ? "VRM1" : "Seed-san")

        let palette: Palette
        let paletteIndex: Int
        let hairStyle: HairStyle
        let accessory: Accessory
        if let explicit = modelIdOverride?.lowercased() {
            // Explicit model showcase (e.g. Settings preview tiles) preserves that model's signature palette.
            if explicit.contains("coral") {
                palette = coralStagePalette
                paletteIndex = 2
                hairStyle = .bob
            } else if explicit.contains("vrm1") {
                palette = vrm1Palette
                paletteIndex = 1
                hairStyle = .short
            } else {
                palette = seedSanPalette
                paletteIndex = 0
                hairStyle = .bob
            }
            accessory = .none
        } else {
            // Live actor avatars spread across all 8 studio colorways × 4 hairstyles × 4 accessories
            // so distinct seats never collapse onto the same teal-haired Seed-san face.
            paletteIndex = Int(mixed % UInt32(studioPalettes.count))
            palette = studioPalettes[paletteIndex]
            let styles = HairStyle.allCases
            hairStyle = styles[Int((mixed >> 8) % UInt32(styles.count))]
            let accessories = Accessory.allCases
            accessory = accessories[Int((mixed >> 16) % UInt32(accessories.count))]
        }

        let phaseFrac = Double((h >> 11) & 0xFF) / 255.0
        let schedule = LivingCharacterTraits.BlinkSchedule(
            firstSec: phaseFrac * 2.0,
            intervalSec: 3.1 + Double((h >> 4) & 0x0F) * 0.08,
            durationSec: 0.14
        )
        return VrmActorTraits(
            actorId: key,
            hash: h,
            modelId: modelId,
            modelName: modelName,
            palette: palette,
            paletteIndex: paletteIndex,
            hairStyle: hairStyle,
            accessory: accessory,
            hasBobHair: hairStyle == .bob,
            blink: schedule
        )
    }

    public static func localAssetStatus(for modelId: String, fileManager: FileManager = .default) -> VrmLocalAssetStatus {
        let home = fileManager.homeDirectoryForCurrentUser
        let safeId = modelId.trimmingCharacters(in: .whitespacesAndNewlines)
        let candidates = [
            home.appendingPathComponent(".xdive/avatars/vrm/\(safeId).vrm"),
            home.appendingPathComponent("Library/Caches/xdive/vrm/\(safeId).vrm"),
        ]
        for url in candidates where fileManager.fileExists(atPath: url.path) {
            return .cached(url)
        }
        return .streamViaStage(modelId: safeId)
    }
}

/// Stylized studio-lit 3D humanoid bust preview for VRM avatars (`seed-san`, `vrm1-constraint-twist`).
/// Renders crisply natively even before the 10MB `.vrm` asset is streamed by `show-an-ai-as-a-living-face`.
public struct VrmAvatarView: View {
    public let actorId: String
    public let modelIdOverride: String?
    public let size: CGFloat
    public let speaking: Bool
    public let speechLevel: Double
    public let lookOverride: CGPoint?
    public let blinkOverride: Double?
    public let mouthOverride: Double?

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.livingAvatarStatic) private var staticShot

    public init(
        actorId: String,
        modelIdOverride: String? = nil,
        size: CGFloat = 38,
        speaking: Bool = false,
        speechLevel: Double = 0,
        lookOverride: CGPoint? = nil,
        blinkOverride: Double? = nil,
        mouthOverride: Double? = nil
    ) {
        self.actorId = actorId
        self.modelIdOverride = modelIdOverride
        self.size = size
        self.speaking = speaking
        self.speechLevel = speechLevel
        self.lookOverride = lookOverride
        self.blinkOverride = blinkOverride
        self.mouthOverride = mouthOverride
    }

    private var traits: VrmActorTraits {
        VrmActorTraits.forActor(actorId, modelIdOverride: modelIdOverride)
    }

    public var body: some View {
        let paused = reduceMotion || staticShot
        let activeTraits = traits
        return TimelineView(.animation(paused: paused)) { ctx in
            let now = ctx.date.timeIntervalSinceReferenceDate
            let look = lookOverride ?? (paused ? CGPoint(x: 0.08, y: -0.04) : CGPoint(
                x: 0.22 * sin(now * 0.45 + Double(activeTraits.hash & 0xFF) * 0.05),
                y: 0.10 * cos(now * 0.35 + Double((activeTraits.hash >> 8) & 0xFF) * 0.05)
            ))
            let blink = blinkOverride ?? (paused ? 0 : LivingCharacterMotion.blinkWeight(
                at: abs(now.truncatingRemainder(dividingBy: 3600)),
                schedule: activeTraits.blink
            ))
            let mouth = mouthOverride ?? (speaking ? (paused ? 0.48 : LivingCharacterMotion.mouthAperture(
                speaking: true,
                speechLevel: speechLevel,
                time: now,
                seed: activeTraits.hash,
                reduceMotion: reduceMotion
            )) : 0)

            Canvas(opaque: false, colorMode: .linear, rendersAsynchronously: false) { context, canvasSize in
                Self.drawVrmBust(
                    in: &context,
                    size: canvasSize,
                    traits: activeTraits,
                    isDark: colorScheme == .dark,
                    look: look,
                    blink: blink,
                    mouthOpen: mouth,
                    speaking: speaking,
                    suppressInternalBorder: false
                )
            }
        }
        .frame(width: size, height: size)
        .clipShape(Circle())
        .accessibilityHidden(true)
    }

    public static func drawVrmBust(
        in context: inout GraphicsContext,
        size: CGSize,
        traits: VrmActorTraits,
        isDark: Bool,
        look: CGPoint,
        blink: Double,
        mouthOpen: Double,
        speaking: Bool,
        suppressInternalBorder: Bool = false
    ) {
        let side = min(size.width, size.height)
        guard side > 1 else { return }
        let s = side / 100.0
        let ox = (size.width - side) * 0.5
        let oy = (size.height - side) * 0.5

        func pt(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
            CGPoint(x: ox + x * s, y: oy + y * s)
        }
        func rect(_ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat) -> CGRect {
            CGRect(x: ox + x * s, y: oy + y * s, width: w * s, height: h * s)
        }

        let p = traits.palette
        let ringInset: CGFloat = suppressInternalBorder ? 0.0 : (speaking ? 3.5 : 2.0)
        let circleRect = rect(ringInset, ringInset, 100 - ringInset * 2, 100 - ringInset * 2)
        let circlePath = Path(ellipseIn: circleRect)

        // 1. Studio 3D stage radial backdrop
        let bgOuter = srgb(isDark ? p.backdropDark : p.backdropLight)
        let bgInner = srgb(p.rimHex, opacity: isDark ? 0.28 : 0.42)
        context.fill(circlePath, with: .color(bgOuter))
        context.fill(
            circlePath,
            with: .radialGradient(
                Gradient(colors: [bgInner, Color.clear]),
                center: pt(36, 28),
                startRadius: 2 * s,
                endRadius: 58 * s
            )
        )

        // 2. Sculpted 3D humanoid bust clipped inside studio sphere
        context.drawLayer { layer in
            layer.clip(to: circlePath)

            // Back hair volume with 3D specular gradient (4 distinct silhouettes)
            let hairGradient = GraphicsContext.Shading.linearGradient(
                Gradient(colors: [srgb(p.hairHighlight), srgb(p.hairPrimary), srgb(p.hairShadow)]),
                startPoint: pt(34, 14),
                endPoint: pt(66, 86)
            )
            var backHair = Path()
            switch traits.hairStyle {
            case .bob:
                backHair.move(to: pt(20, 74))
                backHair.addCurve(to: pt(50, 14), control1: pt(16, 34), control2: pt(28, 14))
                backHair.addCurve(to: pt(80, 74), control1: pt(72, 14), control2: pt(84, 34))
                backHair.addQuadCurve(to: pt(50, 82), control: pt(68, 84))
                backHair.addQuadCurve(to: pt(20, 74), control: pt(32, 84))
            case .short:
                backHair.move(to: pt(24, 60))
                backHair.addCurve(to: pt(50, 14), control1: pt(20, 30), control2: pt(30, 14))
                backHair.addCurve(to: pt(76, 60), control1: pt(70, 14), control2: pt(80, 30))
                backHair.addLine(to: pt(71, 66))
                backHair.addLine(to: pt(29, 66))
            case .longWave:
                backHair.move(to: pt(16, 96))
                backHair.addCurve(to: pt(50, 13), control1: pt(14, 42), control2: pt(26, 13))
                backHair.addCurve(to: pt(84, 96), control1: pt(74, 13), control2: pt(86, 42))
                backHair.addLine(to: pt(16, 96))
            case .twinPuff:
                // Twin side buns / puffs plus rounded crown
                layer.fill(Path(ellipseIn: rect(12, 20, 22, 22)), with: hairGradient)
                layer.fill(Path(ellipseIn: rect(66, 20, 22, 22)), with: hairGradient)
                backHair.move(to: pt(23, 66))
                backHair.addCurve(to: pt(50, 15), control1: pt(20, 32), control2: pt(30, 15))
                backHair.addCurve(to: pt(77, 66), control1: pt(70, 15), control2: pt(80, 32))
                backHair.addQuadCurve(to: pt(23, 66), control: pt(50, 76))
            }
            backHair.closeSubpath()
            layer.fill(backHair, with: hairGradient)

            // Sculpted shoulders & VRM jacket collar
            var torso = Path()
            torso.move(to: pt(16, 102))
            torso.addQuadCurve(to: pt(42, 77), control: pt(24, 80))
            torso.addLine(to: pt(58, 77))
            torso.addQuadCurve(to: pt(84, 102), control: pt(76, 80))
            torso.closeSubpath()
            layer.fill(
                torso,
                with: .linearGradient(
                    Gradient(colors: [srgb(p.outfitPrimary), srgb(0x141722)]),
                    startPoint: pt(50, 76),
                    endPoint: pt(50, 102)
                )
            )

            // Crisp jacket accent V-trim
            var trim = Path()
            trim.move(to: pt(42, 78))
            trim.addLine(to: pt(50, 91))
            trim.addLine(to: pt(58, 78))
            layer.stroke(trim, with: .color(srgb(p.outfitAccent)), style: StrokeStyle(lineWidth: max(1.0, 2.6 * s), lineCap: .round, lineJoin: .round))

            // Neck with ambient occlusion shadow
            let neck = Path(roundedRect: rect(44.5, 67, 11, 14), cornerRadius: 4 * s)
            layer.fill(
                neck,
                with: .linearGradient(
                    Gradient(colors: [srgb(0xE0BDA7), srgb(0xF8E2D4)]),
                    startPoint: pt(50, 67),
                    endPoint: pt(50, 81)
                )
            )

            // 3D-shaded anime/VRM head silhouette
            var face = Path()
            face.move(to: pt(29, 44))
            face.addCurve(to: pt(71, 44), control1: pt(29, 23), control2: pt(71, 23))
            face.addCurve(to: pt(50, 72), control1: pt(71, 61), control2: pt(61, 71))
            face.addCurve(to: pt(29, 44), control1: pt(39, 71), control2: pt(29, 61))
            face.closeSubpath()
            layer.fill(
                face,
                with: .radialGradient(
                    Gradient(colors: [srgb(0xFFF3EB), srgb(0xFCE4D6), srgb(0xE7C5B3)]),
                    center: pt(44, 42),
                    startRadius: 3 * s,
                    endRadius: 34 * s
                )
            )

            // Soft 3D cheek blush
            let blushColor = srgb(0xF29AA0, opacity: 0.34)
            layer.fill(Path(ellipseIn: rect(33, 53.5, 7.5, 4.0)), with: .color(blushColor))
            layer.fill(Path(ellipseIn: rect(59.5, 53.5, 7.5, 4.0)), with: .color(blushColor))

            // Expressive VRM anime eyes with iris gradient, gaze, specular catchlight & blink
            let gazeDx = CGFloat(look.x) * 2.4
            let gazeDy = CGFloat(look.y) * 1.6
            let eyeScaleY = CGFloat(max(0.08, 1.0 - blink))
            let eyeY: CGFloat = 49.0
            let lashW = max(0.85, 2.2 * s)

            if blink >= 0.78 {
                for ex: CGFloat in [40.5, 59.5] {
                    var lid = Path()
                    lid.move(to: pt(ex - 4.4, eyeY + 0.8))
                    lid.addQuadCurve(to: pt(ex + 4.4, eyeY + 0.8), control: pt(ex, eyeY + 3.4))
                    layer.stroke(lid, with: .color(srgb(0x23202A)), style: StrokeStyle(lineWidth: lashW, lineCap: .round))
                }
            } else {
                for ex: CGFloat in [40.5, 59.5] {
                    let sclera = Path(ellipseIn: rect(ex - 4.6, eyeY - 4.8 * eyeScaleY, 9.2, 9.6 * eyeScaleY))
                    layer.fill(sclera, with: .color(.white))

                    let ix = ex + gazeDx
                    let iy = eyeY + gazeDy
                    let irisRect = rect(ix - 3.1, iy - 3.7 * eyeScaleY, 6.2, 7.4 * eyeScaleY)
                    layer.fill(
                        Path(ellipseIn: irisRect),
                        with: .linearGradient(
                            Gradient(colors: [srgb(0x1D1E2C), srgb(p.irisHex), srgb(p.hairHighlight)]),
                            startPoint: pt(ix, iy - 3.6),
                            endPoint: pt(ix, iy + 3.6)
                        )
                    )

                    // Crisp upper eyelash
                    var lash = Path()
                    lash.move(to: pt(ex - 5.0, eyeY - 3.2 * eyeScaleY))
                    lash.addQuadCurve(to: pt(ex + 5.0, eyeY - 3.0 * eyeScaleY), control: pt(ex, eyeY - 6.0 * eyeScaleY))
                    layer.stroke(lash, with: .color(srgb(0x1E1B26)), style: StrokeStyle(lineWidth: lashW, lineCap: .round))

                    // Specular anime catchlight
                    if blink < 0.45 {
                        layer.fill(
                            Path(ellipseIn: rect(ix - 1.8, iy - 2.3 * eyeScaleY, 2.2, 2.2 * eyeScaleY)),
                            with: .color(.white.opacity(0.95))
                        )
                    }
                }
            }

            // Mouth (lip-sync or warm VRM smile)
            let mouthY: CGFloat = 61.5
            if mouthOpen > 0.05 {
                let mRx = CGFloat(2.8 + 2.2 * mouthOpen)
                let mRy = CGFloat(1.4 + 3.8 * mouthOpen)
                layer.fill(Path(ellipseIn: rect(50 - mRx, mouthY - mRy, mRx * 2, mRy * 2)), with: .color(srgb(0x7A3A48)))
            } else {
                var smile = Path()
                smile.move(to: pt(46.2, mouthY))
                smile.addQuadCurve(to: pt(53.8, mouthY), control: pt(50, mouthY + 2.6))
                layer.stroke(smile, with: .color(srgb(0x7A4B4E)), style: StrokeStyle(lineWidth: max(0.7, 1.6 * s), lineCap: .round))
            }

            // Sculpted front bangs + anime halo sheen
            var bangs = Path()
            bangs.move(to: pt(24, 46))
            bangs.addCurve(to: pt(50, 17), control1: pt(24, 24), control2: pt(34, 17))
            bangs.addCurve(to: pt(76, 46), control1: pt(66, 17), control2: pt(76, 24))
            bangs.addLine(to: pt(71, 47))
            bangs.addQuadCurve(to: pt(62, 34), control: pt(68, 36))
            bangs.addLine(to: pt(57, 43))
            bangs.addLine(to: pt(51, 33))
            bangs.addLine(to: pt(44, 43))
            bangs.addLine(to: pt(38, 34))
            bangs.addQuadCurve(to: pt(29, 47), control: pt(32, 36))
            bangs.closeSubpath()
            layer.fill(
                bangs,
                with: .linearGradient(
                    Gradient(colors: [srgb(p.hairHighlight), srgb(p.hairPrimary), srgb(p.hairShadow)]),
                    startPoint: pt(35, 17),
                    endPoint: pt(65, 48)
                )
            )

            // Studio specular hair crown rim highlight
            var sheen = Path()
            sheen.move(to: pt(34, 28))
            sheen.addQuadCurve(to: pt(63, 27), control: pt(48, 22))
            layer.stroke(sheen, with: .color(Color.white.opacity(0.45)), style: StrokeStyle(lineWidth: max(0.9, 2.2 * s), lineCap: .round))

            // Distinct optional accessory (glasses, hairpin, or studio headphones)
            switch traits.accessory {
            case .none:
                break
            case .glasses:
                let frameW = max(0.85, 2.0 * s)
                let frameColor = srgb(0x232432, opacity: 0.85)
                layer.stroke(Path(ellipseIn: rect(33.5, 42.5, 14.0, 12.6)), with: .color(frameColor), lineWidth: frameW)
                layer.stroke(Path(ellipseIn: rect(52.5, 42.5, 14.0, 12.6)), with: .color(frameColor), lineWidth: frameW)
                var bridge = Path()
                bridge.move(to: pt(47.5, 48.5))
                bridge.addLine(to: pt(52.5, 48.5))
                layer.stroke(bridge, with: .color(frameColor), lineWidth: frameW)
            case .hairpin:
                let clip = Path(roundedRect: rect(58, 30, 11.5, 4.2), cornerRadius: 2.0 * s)
                layer.fill(clip, with: .color(srgb(p.outfitAccent)))
                layer.stroke(clip, with: .color(Color.white.opacity(0.65)), lineWidth: max(0.6, 1.0 * s))
            case .headphones:
                let bandColor = srgb(p.outfitPrimary)
                let padColor = srgb(p.outfitAccent)
                var arc = Path()
                arc.move(to: pt(24, 46))
                arc.addCurve(to: pt(76, 46), control1: pt(22, 12), control2: pt(78, 12))
                layer.stroke(arc, with: .color(bandColor), style: StrokeStyle(lineWidth: max(1.4, 3.6 * s), lineCap: .round))
                layer.fill(Path(roundedRect: rect(19.5, 43, 7.5, 15), cornerRadius: 3.5 * s), with: .color(padColor))
                layer.fill(Path(roundedRect: rect(73.0, 43, 7.5, 15), cornerRadius: 3.5 * s), with: .color(padColor))
            }
        }

        // 3. Crisp studio sphere rim border
        if !suppressInternalBorder {
            let rim = speaking
                ? srgb(p.outfitAccent, opacity: 0.92)
                : (isDark ? srgb(p.rimHex, opacity: 0.32) : srgb(p.hairShadow, opacity: 0.24))
            context.stroke(
                circlePath,
                with: .color(rim),
                lineWidth: speaking ? max(1.0, side * 0.055) : max(0.65, side * 0.028)
            )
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
}
