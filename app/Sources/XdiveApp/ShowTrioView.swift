import AppKit
import ScreenLookMacChrome
import SwiftUI
import XdiveClient
import XdiveCore
import XdiveRoomKit

/// Shared resources for the living onboarding world:
/// - `how-they-move.json` (how the three move, shared with goxdive.com and the film)
/// - `rim.webp`, `sky.webp`, `ground.webp` (the painted torn sky hole, drifting sky, and daylight shaft from `first-start-parts/`)
@MainActor enum LivingCursorAssets {
    struct StageLayers {
        let rim: CGImage?
        let sky: CGImage?
        let ground: CGImage?
    }

    private static var cachedMotion: Show.LivingMotion?
    private static var cachedLayers: StageLayers?

    /// Shared motion parameters from `how-they-move.json`.
    static var motion: Show.LivingMotion {
        if let cachedMotion { return cachedMotion }
        var urls: [URL] = []
        if let bundled = Bundle.xdiveApp.url(forResource: "how-they-move", withExtension: "json", subdirectory: "living-cursors") {
            urls.append(bundled)
        }
        if let client = Bundle.xdiveClient.file("how-they-move.json", in: "mac-look-app") {
            urls.append(client)
        }
        let loaded = Show.LivingMotion.load(from: urls)
        cachedMotion = loaded
        return loaded
    }

    /// Painted sky-hole layers (`rim.webp`, `sky.webp`, `ground.webp`) from bundled `living-cursors/`.
    static var layers: StageLayers {
        if let cachedLayers { return cachedLayers }
        let dirs: [URL] = [
            Bundle.xdiveApp.resourceURL?.appendingPathComponent("living-cursors"),
        ].compactMap { $0 }

        func load(_ name: String) -> CGImage? {
            for dir in dirs {
                for ext in ["webp", "png"] {
                    let url = dir.appendingPathComponent("\(name).\(ext)")
                    if FileManager.default.fileExists(atPath: url.path),
                       let img = NSImage(contentsOf: url)?.cgImage(forProposedRect: nil, context: nil, hints: nil) {
                        return img
                    }
                }
            }
            return nil
        }

        let found = StageLayers(rim: load("rim"), sky: load("sky"), ground: load("ground"))
        cachedLayers = found
        return found
    }
}

/// The torn hole into our painted sky at the top edge of the dark `#05061a` screen:
/// - `.daylightGround`: `ground.webp` (1.045 × width breathing ±3% over 7s, 1.075 × height from top edge) + golden dust motes
/// - `.skyBehind`: `sky.webp` (0.62 × width drifting 5 pt/s left, masked cleanly inside the cloud wreath ellipse)
/// - `.edgeInFront`: `rim.webp` (wreath of painted lavender/coral/golden clouds hanging from top edge, springs open & closes at end)
struct ShowSkyHoleView: View {
    enum Layer { case daylightGround, skyBehind, edgeInFront }

    let layer: Layer
    let stageSize: CGSize
    /// 0..1.12 how wide the torn cloud wreath is open (springs open at start; closes to 0 at end into the menu-bar sign).
    let holeOpen: Double
    /// 0..1 how strong the warm daylight shaft & spot on the ground are.
    let daylight: Double
    /// 0 in hero ring mode (`0.63 * W` wide wreath), 1 in top lamp/steps mode (`0.44 * W` wide wreath).
    let lampFactor: Double
    let alive: Double
    var isCalm = false

    private var wreathWidth: CGFloat {
        let baseShare = Show.mix(0.63, 0.31, min(max(lampFactor, 0), 1))
        return stageSize.width * CGFloat(baseShare) * CGFloat(max(holeOpen, 0))
    }

    private var wreathHeight: CGFloat {
        guard let rim = LivingCursorAssets.layers.rim, rim.width > 0 else {
            return wreathWidth * (246.0 / 1051.0)
        }
        return wreathWidth * CGFloat(rim.height) / CGFloat(rim.width)
    }

    var body: some View {
        if stageSize.width > 0 && stageSize.height > 0 {
            let layers = LivingCursorAssets.layers
            let cx = stageSize.width / 2

            Group {
                switch layer {
                case .daylightGround:
                    if daylight > 0.005, let ground = layers.ground {
                        let breath: CGFloat = isCalm ? 1.045 : CGFloat(1.045 + 0.03 * sin(alive * 0.9))
                        let drawW = stageSize.width * breath
                        let drawH = stageSize.height * 1.075
                        let groundOpacity = Show.mix(0.92, 0.42, min(max(lampFactor, 0), 1)) * min(daylight, 1)
                        ZStack(alignment: .topLeading) {
                            Image(decorative: ground, scale: 1)
                                .resizable()
                                .frame(width: drawW, height: drawH)
                                .position(x: cx, y: drawH / 2)
                                .opacity(groundOpacity)
                                .blendMode(.screen)

                            // Golden sunlit dust motes drifting inside the daylight shaft (suppressed under Reduce Motion).
                            if !isCalm {
                                Canvas { ctx, size in
                                    let alphaBase = min(daylight, 1) * Show.mix(0.68, 0.32, lampFactor)
                                    for i in 0..<72 {
                                        let h1 = Double((i &* 2654435761) & 0xffff) / 65535.0
                                        let h2 = Double(((i + 37) &* 2246822519) & 0xffff) / 65535.0
                                        let s = 0.6 + h1 * 1.5
                                        let v = (h2 + alive * 0.018 * s).truncatingRemainder(dividingBy: 1.0)
                                        let u = (h1 - 0.5) + sin(alive * 0.35 + Double(i) * 0.7) * 0.03
                                        let halfW = Show.mix(0.13, 0.31, v) * Double(size.width)
                                        let fadeV = smooth(0, 0.1, v) * (1 - smooth(0.86, 1.0, v))
                                        let twinkle = 0.5 + 0.5 * sin(alive * 1.7 + Double(i) * 1.9)
                                        let op = alphaBase * max(0, 1 - abs(u * 2)) * fadeV * twinkle
                                        guard op > 0.02 else { continue }
                                        let px = Double(cx) + u * 2 * halfW
                                        let py = v * Double(size.height)
                                        ctx.fill(
                                            Path(ellipseIn: CGRect(x: px - s, y: py - s, width: s * 2, height: s * 2)),
                                            with: .color(Color(hex: "#FFE9B8").opacity(op))
                                        )
                                    }
                                }
                                .blendMode(.plusLighter)
                            }
                        }
                        .frame(width: stageSize.width, height: stageSize.height, alignment: .topLeading)
                    }

                case .skyBehind:
                    if holeOpen > 0.01, let sky = layers.sky {
                        let wide = wreathWidth
                        let tall = wreathHeight
                        let skyW = stageSize.width * 0.62
                        let skyH = skyW * CGFloat(sky.height) / CGFloat(max(sky.width, 1))
                        let travel = min(Double(skyW) * 0.11, 48.0)
                        let drift: CGFloat = isCalm ? 0 : CGFloat(-sin(alive * 0.14) * travel)
                        Image(decorative: sky, scale: 1)
                            .resizable()
                            .frame(width: skyW * 1.3, height: skyH * 1.3)
                            .position(x: cx + drift, y: skyH * 0.55 - 40)
                            .frame(width: stageSize.width, height: stageSize.height, alignment: .topLeading)
                            .mask {
                                Ellipse()
                                    .frame(width: wide * 0.58, height: tall * 1.52)
                                    .position(x: cx + wide * 0.012, y: -4)
                            }
                    }

                case .edgeInFront:
                    if holeOpen > 0.01, let rim = layers.rim {
                        let wide = wreathWidth
                        let tall = wreathHeight
                        Image(decorative: rim, scale: 1)
                            .resizable()
                            .frame(width: wide, height: tall)
                            .position(x: cx, y: tall / 2 - 2)
                            .frame(width: stageSize.width, height: stageSize.height, alignment: .topLeading)
                    }
                }
            }
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }
    }

    private func smooth(_ a: Double, _ b: Double, _ v: Double) -> Double {
        let u = min(max((v - a) / max(b - a, 1e-6), 0), 1)
        return u * u * (3 - 2 * u)
    }
}

/// Real SwiftUI text cut out of the dark so the slowly drifting painted sky shows through the letters (brightened with 56% cream),
/// matching `first-start-parts/README.md`: real text at any size, in any language, and fully accessible to VoiceOver.
struct ShowSkyMaskedText: View {
    let text: String
    let size: CGFloat
    let tracking: CGFloat
    let alive: Double
    var isCalm = false

    var body: some View {
        let label = Text(text)
            .font(ShowType.display(size))
            .tracking(tracking)
            .fixedSize()

        if let sky = LivingCursorAssets.layers.sky {
            label
                .hidden()
                .overlay {
                    GeometryReader { geo in
                        if geo.size.width > 0 && geo.size.height > 0 {
                            let w = max(geo.size.width * 1.6, 520)
                            let h = w * CGFloat(sky.height) / CGFloat(max(sky.width, 1))
                            let travel = min(55.0, max((w - geo.size.width) * 0.42, 0))
                            let drift: CGFloat = isCalm ? 0 : CGFloat(sin(alive * 0.18)) * travel
                            ZStack {
                                Image(decorative: sky, scale: 1)
                                    .resizable()
                                    .frame(width: w, height: h)
                                    .offset(x: -drift, y: h * 0.08)
                                Color(hex: "#FFF8E6").opacity(0.56)
                            }
                            .frame(width: geo.size.width, height: geo.size.height)
                        }
                    }
                }
                .mask(label)
                .shadow(color: Color(hex: "#FFCD82").opacity(0.55), radius: size * 0.24)
                .shadow(color: .black.opacity(0.45), radius: size * 0.22, y: size * 0.05)
        } else {
            label
                .foregroundStyle(Color(hex: "#FFF8E6"))
                .shadow(color: Color(hex: "#FFCD82").opacity(0.5), radius: size * 0.2)
        }
    }
}

/// The free fourth place torn out of the dark in the same stemless sculpted cursor shape as xDive's three pointers,
/// with the slowly drifting painted sky behind it and a warm cloud-lit rim. In the hero ring this free place IS the button.
struct ShowFreePlaceView: View {
    let slot: Show.TrioFreeSlotNow
    let unit: CGFloat
    let alive: Double
    var isCalm = false
    var onPress: (() -> Void)? = nil

    /// Stemless sculpted pointer silhouette matching xDive's three cursors, rotated around its tip at the center of the canvas.
    private struct CenteredPointerCutout: Shape {
        let scale: CGFloat
        let rotRad: Double

        func path(in rect: CGRect) -> Path {
            let c = CGFloat(cos(rotRad)), s = CGFloat(sin(rotRad))
            let cx = rect.midX, cy = rect.midY
            func pt(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
                let lx = x * scale, ly = y * scale
                return CGPoint(x: cx + lx * c - ly * s, y: cy + lx * s + ly * c)
            }
            // Sculpted stemless arrowhead with soft rounded tip, curved corners, and concave notched base.
            var p = Path()
            p.move(to: pt(0.55, 1.3))
            p.addQuadCurve(to: pt(1.5, 0.45), control: pt(0.0, 0.0))
            p.addLine(to: pt(14.0, 9.8))
            p.addQuadCurve(to: pt(13.6, 11.6), control: pt(15.1, 10.65))
            p.addLine(to: pt(8.15, 12.15))
            p.addQuadCurve(to: pt(7.05, 12.95), control: pt(7.45, 12.25))
            p.addLine(to: pt(4.85, 17.85))
            p.addQuadCurve(to: pt(3.25, 17.75), control: pt(4.0, 19.25))
            p.closeSubpath()
            return p
        }
    }

    var body: some View {
        if slot.seen > 0.01 {
            let pulse = isCalm ? 4.8 : 4.8 + 0.18 * sin(alive * 4.5)
            let scale = CGFloat(pulse * (1 - pow(1 - slot.seen, 2))) * unit
            let box = max(scale * 44, 120)
            let rotRad = slot.angleRad - .pi / 2 + 0.42
            let glowR = CGFloat(isCalm ? 20 : 24 + 6 * sin(alive * 4.5)) * unit

            let shape = CenteredPointerCutout(scale: scale, rotRad: rotRad)
            let cutout = ZStack {
                if let sky = LivingCursorAssets.layers.sky {
                    let travel = min(Double(box) * 0.45, 54.0)
                    let drift: CGFloat = isCalm ? 0 : CGFloat(sin(alive * 0.16) * travel)
                    ZStack {
                        Image(decorative: sky, scale: 1)
                            .resizable()
                            .aspectRatio(contentMode: .fill)
                            .frame(width: box * 3.4, height: box * 1.9)
                            .offset(x: -drift, y: -box * 0.18)
                        LinearGradient(
                            colors: [Color(hex: "#FFF8E6").opacity(0.32), Color(hex: "#FFD9A0").opacity(0.34)],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                    }
                } else {
                    Color(hex: "#9AD5FF")
                }
            }
            .frame(width: box, height: box)
            .mask { shape.fill(.white) }
            .overlay {
                shape.stroke(
                    LinearGradient(
                        colors: [Color(hex: "#FFF8E6").opacity(0.95), Color(hex: "#FFD48A").opacity(0.75)],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    ),
                    style: StrokeStyle(lineWidth: max(2.0, 0.55 * scale), lineJoin: .round)
                )
            }
            .shadow(color: Color(hex: "#FFD68C").opacity(0.84), radius: glowR)
            .opacity(slot.seen)

            if let onPress {
                Button(action: onPress) {
                    cutout.contentShape(Circle())
                }
                .buttonStyle(TactilePressStyle(isIcon: true))
                .position(slot.tip)
                .accessibilityLabel("Take your place")
            } else {
                cutout
                    .position(slot.tip)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
    }
}

/// The three cursors with a face, orange, pink and blue, as the film moves them, plus the torn-sky free place, golden click ripples, and
/// pastel petals.
struct ShowTrioView: View {
    let trio: Show.TrioNow
    let stageSize: CGSize
    let unit: CGFloat
    var isStill = false
    /// Non-nil in `StepsView`: clicking the three cursors at the sky hole swirls them into a tip-on-tip click burst.
    var onTap: (() -> Void)? = nil
    /// Non-nil in the opening hero ring: pressing the free place (or anywhere) clicks all tips into the middle.
    var onFreePlace: (() -> Void)? = nil

    @StateObject private var herd = FaceHerd()

    var body: some View {
        if trio.seen > 0.001, !trio.cursors.isEmpty, stageSize.width > 0, stageSize.height > 0 {
            ZStack(alignment: .topLeading) {
                Color.clear.allowsHitTesting(false)

                // 1. Expanding warm golden click ripples from tip-on-tip contact (suppressed under Reduce Motion).
                if !trio.isCalm {
                    ForEach(trio.cursors) { cursor in
                        if let progress = cursor.ringProgress, progress < 1 {
                            clickRing(for: cursor, progress: progress)
                                .allowsHitTesting(false)
                        }
                    }
                }

                // 2. The 4th free slot torn out of the dark with painted sky behind it (hero ring mode).
                if let free = trio.freeSlot, free.seen > 0.01 {
                    ShowFreePlaceView(
                        slot: free,
                        unit: unit,
                        alive: trio.cursors.first?.alive ?? 0,
                        isCalm: trio.isCalm,
                        onPress: onFreePlace
                    )
                }

                // 3. The three painted cursors, cross-fading cleanly into the canonical faceless mark on menu-bar fly-home.
                if trio.markBlend < 0.995 {
                    ForEach(herd.poses(for: trio, motion: LivingCursorAssets.motion, isStill: isStill), id: \.who) {
                        TrioFaceView(pose: $0)
                    }
                    .opacity(1 - trio.markBlend)
                }
                if trio.markBlend > 0.005 {
                    let side = max(trio.size * 0.95, 20)
                    XdiveBrandMark(size: side)
                        .shadow(color: Color(red: 8 / 255, green: 16 / 255, blue: 44 / 255).opacity(0.35), radius: side * 0.08, y: side * 0.04)
                        .position(trio.middle)
                        .opacity(trio.markBlend)
                        .allowsHitTesting(false)
                }

                // 4. Warm daylight contact spark + pastel petal burst at tip-on-tip clicks (or soft change of light under Reduce Motion).
                if let spark = trio.spark, spark.strength > 0.04 {
                    clickSpark(spark, isCalm: trio.isCalm)
                        .allowsHitTesting(false)
                }
                if !trio.isCalm {
                    petalsLayer
                        .allowsHitTesting(false)
                }

                // 5. Interactive tap target at the top daylight sky hole in `StepsView` (zero block rising under mouse).
                if let onTap, trio.lampFactor > 0.7 {
                    let hitW = max(210 * unit, 110), hitH = max(112 * unit, 68)
                    Button(action: onTap) { Color.clear.contentShape(Rectangle()) }
                        .buttonStyle(.plain)
                        .frame(width: hitW, height: hitH)
                        .position(x: trio.middle.x, y: trio.middle.y + 36 * unit)
                        .accessibilityLabel("xDive living cursors")
                }
            }
            .frame(width: stageSize.width, height: stageSize.height, alignment: .topLeading)
            .opacity(trio.seen)
            .accessibilityHidden(onTap == nil && onFreePlace == nil)
        }
    }

    private func clickRing(for cursor: Show.TrioCursorNow, progress: Double) -> some View {
        let ease = 1 - pow(1 - progress, 2.4)
        let maxR = (trio.lampFactor > 0.5 ? 78.0 : 165.0) * unit
        let radius = max(10 * unit, maxR * (0.1 + 0.9 * ease))
        let fade = pow(1 - progress, 1.5)
        return Circle()
            .fill(
                RadialGradient(
                    stops: [
                        .init(color: .clear, location: 0.0),
                        .init(color: Color(hex: "#FFCE7C").opacity(0.68 * fade), location: 0.72),
                        .init(color: .clear, location: 1.0),
                    ],
                    center: .center,
                    startRadius: max(0, radius * 0.52),
                    endRadius: radius
                )
            )
            .frame(width: radius * 2, height: radius * 2)
            .blendMode(.plusLighter)
            .position(cursor.tip)
    }

    private func clickSpark(_ spark: Show.TrioSparkNow, isCalm: Bool) -> some View {
        let s = spark.strength
        let haloR = (trio.lampFactor > 0.5 ? 58 : (isCalm ? 118 : 148)) * unit * CGFloat(0.65 + 0.55 * s)
        return ZStack {
            Circle()
                .fill(RadialGradient(
                    colors: [Color(hex: "#FFF3CF").opacity(0.9 * s), Color(hex: "#FFCE7C").opacity(0.45 * s), .clear],
                    center: .center,
                    startRadius: 0,
                    endRadius: haloR
                ))
                .frame(width: haloR * 2, height: haloR * 2)
                .blendMode(.plusLighter)
        }
        .position(spark.at)
    }

    /// Delicate pastel blossom petals tumbling down from the torn sky hole and bursting out from tip-on-tip clicks.
    private var petalsLayer: some View {
        let palette = ["#FF9FB6", "#FFD0A8", "#FFF0CF", "#FF7FA0", "#FFC24D"]
        let alive = trio.cursors.first?.alive ?? 0
        let clickRingP = trio.cursors.compactMap(\.ringProgress).min()
        let burstOrigin = trio.spark?.at ?? trio.middle

        return Canvas { ctx, size in
            // 1. Ambient petals drifting gently down from the torn sky hole during hero opening.
            if trio.lampFactor < 0.75 {
                let ambientAlpha = (1 - trio.lampFactor) * 0.82
                for i in 0..<18 {
                    let h1 = Double((i &* 1597334677) & 0xffff) / 65535.0
                    let h2 = Double(((i + 19) &* 3812015801) & 0xffff) / 65535.0
                    let period = 7.5 + h2 * 3.5
                    let age = (alive + h1 * period).truncatingRemainder(dividingBy: period)
                    let frac = age / period
                    let x = Double(size.width) * 0.5 + (h1 - 0.5) * Double(size.width) * 0.44 + sin(age * 1.9 + Double(i)) * 28
                    let y = 30.0 + frac * Double(size.height) * 0.92
                    let fade = min(age * 1.8, 1.0) * min((period - age) * 1.4, 1.0) * ambientAlpha
                    guard fade > 0.03 else { continue }
                    drawPetal(&ctx, x: x, y: y, angle: age * (h2 - 0.5) * 4.2 + Double(i), scaleY: 0.45 + 0.4 * sin(age * 3 + Double(i)), size: (5 + h2 * 5) * Double(unit), colour: palette[i % palette.count], alpha: fade)
                }
            }

            // 2. Joyful petal scatter right from the tip-on-tip click point!
            if let p = clickRingP, p > 0.005, p < 0.98 {
                let count = trio.lampFactor > 0.5 ? 10 : 26
                let fade = pow(1 - p, 1.15)
                for i in 0..<count {
                    let a = (Double(i) / Double(count)) * .pi * 2 + Double(i % 3) * 0.21
                    let v = (140.0 + Double((i &* 2654435761) & 0xff) * 1.8) * (trio.lampFactor > 0.5 ? 0.5 : 1.0) * Double(unit)
                    let travel = 1 - exp(-p * 2.8)
                    let x = Double(burstOrigin.x) + cos(a) * v * travel * 0.65
                    let y = Double(burstOrigin.y) + sin(a) * v * travel * 0.65 + p * p * 70 * Double(unit)
                    let sz = (5.0 + Double(i % 5) * 1.1) * Double(unit)
                    drawPetal(&ctx, x: x, y: y, angle: a + p * 5.0, scaleY: 0.5 + 0.35 * sin(p * 10 + Double(i)), size: sz, colour: palette[i % palette.count], alpha: fade)
                }
            }
        }
    }

    private func drawPetal(_ ctx: inout GraphicsContext, x: Double, y: Double, angle: Double, scaleY: Double, size: Double, colour: String, alpha: Double) {
        var copy = ctx
        copy.translateBy(x: x, y: y)
        copy.rotate(by: .radians(angle))
        copy.scaleBy(x: 1, y: max(0.2, scaleY))
        var path = Path()
        path.move(to: CGPoint(x: -size, y: 0))
        path.addQuadCurve(to: CGPoint(x: size, y: 0), control: CGPoint(x: 0, y: -size * 0.9))
        path.addQuadCurve(to: CGPoint(x: -size, y: 0), control: CGPoint(x: 0, y: size * 0.7))
        copy.fill(path, with: .color(Color(hex: colour).opacity(alpha)))
    }
}
