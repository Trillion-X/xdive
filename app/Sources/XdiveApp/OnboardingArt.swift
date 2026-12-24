import AppKit
import ScreenLookMacChrome
import XdiveClient
import XdiveCore
import SwiftUI

// Decorative Liquid Glass art & interactive Lightspeed Proof for onboarding.
// Decorative art is hidden from VoiceOver; every fact it shows is also in text.

/// Canonical four spatial layers in `xdive` (displayed top-to-bottom from `04` down to `01`,
/// rising physically above the user's real Mac desktop).
enum LayeredSpacePlane: Int, CaseIterable, Identifiable, Sendable {
    case yourDesktop = 1
    case friends = 2
    case lindaAI = 3
    case unlimitedAI = 4

    var id: Int { rawValue }

    /// Visual top-to-bottom order matching the isometric stack and right typographic rail.
    static let topToBottom: [LayeredSpacePlane] = [.unlimitedAI, .lindaAI, .friends, .yourDesktop]

    var badge: String { String(format: "%02d", rawValue) }

    var title: String {
        switch self {
        case .yourDesktop: return "Your Desktop"
        case .friends: return "Friends & Coworkers"
        case .lindaAI: return "Linda AI"
        case .unlimitedAI: return "Unlimited AI Spaces"
        }
    }

    var subtitle: String {
        switch self {
        case .yourDesktop: return "Your apps stay untouched"
        case .friends: return "Point and circle on glass"
        case .lindaAI: return "Updates Notes without your mouse"
        case .unlimitedAI: return "Any AI in its own space"
        }
    }

    var accent: Color {
        switch self {
        case .yourDesktop: return P.sky
        case .friends: return P.canopy
        case .lindaAI: return P.landed
        case .unlimitedAI: return P.prismViolet
        }
    }
}

/// Deterministic layout & animation math for `LayeredSpacesArt` (100% pure `Theme.Palette` tokens).
enum LayeredSpacesLayout {
    static let stageSize = CGSize(width: 276, height: 248)
    static let plateSize = CGSize(width: 152, height: 84)
    static let rowHeight: CGFloat = 54
    static let railTopPadding: CGFloat = 16

    /// Vertical center of each plane inside `stageSize` (`54pt` exact rhythm, zero overlap).
    static func centerY(for plane: LayeredSpacePlane) -> CGFloat {
        switch plane {
        case .unlimitedAI: return 43
        case .lindaAI: return 97
        case .friends: return 151
        case .yourDesktop: return 205
        }
    }

    struct FlowBeam: Sendable {
        let from: LayeredSpacePlane
        let to: LayeredSpacePlane
        let xFraction: CGFloat
        let startTime: Double
        let duration: Double
        let tone: Tone

        enum Tone: Sendable {
            case canopy, landed, violet, sky

            var color: Color {
                switch self {
                case .canopy: return P.canopy
                case .landed: return P.landed
                case .violet: return P.prismViolet
                case .sky: return P.sky
                }
            }
        }

        /// Normalized travel progress `0...1` while active, or `nil` when idle at `t`.
        func progress(at t: Double) -> Double? {
            guard t >= startTime, t <= startTime + duration else { return nil }
            let raw = (t - startTime) / duration
            return 1.0 - pow(1.0 - raw, 3.0)
        }
    }

    static let cycleDuration: Double = 8.4
    /// Crisp static snapshot moment (Scenario 1 mid-flow: Desktop -> Friends -> Linda AI).
    static let staticSnapshotTime: Double = 1.65

    /// Two cycling scenarios:
    /// 1. `0.0..<4.2s`: Desktop -> crimson ink on Friends -> Linda AI -> emerald confirm to Desktop.
    /// 2. `4.2..<8.4s`: Unlimited AI Spaces parallel beams (violet + sky) -> Desktop without touching cursor.
    static let beams: [FlowBeam] = [
        FlowBeam(from: .yourDesktop, to: .friends, xFraction: 0.39, startTime: 0.15, duration: 1.55, tone: .canopy),
        FlowBeam(from: .friends, to: .lindaAI, xFraction: 0.50, startTime: 1.05, duration: 1.65, tone: .landed),
        FlowBeam(from: .lindaAI, to: .yourDesktop, xFraction: 0.62, startTime: 2.15, duration: 1.70, tone: .landed),
        FlowBeam(from: .unlimitedAI, to: .yourDesktop, xFraction: 0.41, startTime: 4.35, duration: 2.35, tone: .violet),
        FlowBeam(from: .unlimitedAI, to: .yourDesktop, xFraction: 0.60, startTime: 4.65, duration: 2.35, tone: .sky),
        FlowBeam(from: .lindaAI, to: .yourDesktop, xFraction: 0.50, startTime: 5.15, duration: 2.05, tone: .landed),
    ]

    /// Planes participating at phase `t` in the automatic cycle.
    static func activePlanes(at t: Double) -> Set<LayeredSpacePlane> {
        var active: Set<LayeredSpacePlane> = []
        for beam in beams where beam.progress(at: t) != nil {
            active.insert(beam.from)
            active.insert(beam.to)
        }
        if active.isEmpty {
            return t < 4.2 ? [.yourDesktop, .friends, .lindaAI] : [.unlimitedAI, .lindaAI, .yourDesktop]
        }
        return active
    }
}

/// Native SwiftUI isometric 4-plane layered spaces visualization with subtle animated vertical
/// flow pulses across `Your Desktop`, `Friends & Coworkers`, `Linda AI`, and `Unlimited AI Spaces`.
/// Uses strictly `Theme.Palette` (`P.*`) tokens for dark + light Screen Look parity and honors
/// `accessibilityReduceMotion` + `onboardingStatic`.
struct LayeredSpacesArt: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.onboardingStatic) private var isStatic
    @Environment(\.colorScheme) private var colorScheme
    @ViewState private var cycleEpoch: Date = Date()
    @ViewState private var hoveredPlane: LayeredSpacePlane?
    @ViewState private var selectedPlane: LayeredSpacePlane?

    private var focusedPlane: LayeredSpacePlane? {
        hoveredPlane ?? selectedPlane
    }

    private func phase(at date: Date) -> Double {
        if reduceMotion || isStatic { return LayeredSpacesLayout.staticSnapshotTime }
        let raw = max(0, date.timeIntervalSince(cycleEpoch))
        return raw.truncatingRemainder(dividingBy: LayeredSpacesLayout.cycleDuration)
    }

    var body: some View {
        let paused = reduceMotion || isStatic || focusedPlane != nil
        return TimelineView(.animation(minimumInterval: 1.0 / 60, paused: paused)) { ctx in
            let t = phase(at: ctx.date)
            content(at: t)
        }
        .accessibilityElement(children: .ignore)
        .obLabel("Layered spaces: Your Desktop, Friends & Coworkers, Linda AI, and Unlimited AI Spaces.")
    }

    private func content(at t: Double) -> some View {
        let activeSet: Set<LayeredSpacePlane> = {
            if let focused = focusedPlane { return [focused] }
            return LayeredSpacesLayout.activePlanes(at: t)
        }()

        return HStack(alignment: .center, spacing: 22) {
            isometricStack(at: t, activeSet: activeSet)
            typographicRail(activeSet: activeSet)
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 12)
        .obGlassCard(selected: false, cornerRadius: Theme.Radius.card)
    }

    private func isometricStack(at t: Double, activeSet: Set<LayeredSpacePlane>) -> some View {
        let stage = LayeredSpacesLayout.stageSize
        let isDark = colorScheme == .dark

        return ZStack {
            // Subtle radial stage depth behind the 4 floating planes (strictly Theme.Palette tokens)
            Ellipse()
                .fill(
                    RadialGradient(
                        colors: [
                            P.prismCobalt.opacity(isDark ? 0.24 : 0.14),
                            P.prismViolet.opacity(isDark ? 0.14 : 0.08),
                            Color.clear,
                        ],
                        center: .center,
                        startRadius: 8,
                        endRadius: 122
                    )
                )
                .frame(width: 240, height: 220)
                .blur(radius: 18)

            // Back-to-front vertical stack (01 Your Desktop at bottom, 04 Unlimited AI Spaces at top)
            ForEach(LayeredSpacePlane.allCases, id: \.self) { plane in
                let active = activeSet.contains(plane)
                let dimmed = !active && focusedPlane != nil
                isometricPlate(for: plane, active: active, dimmed: dimmed)
                    .position(x: stage.width * 0.5, y: LayeredSpacesLayout.centerY(for: plane))
                    .zIndex(Double(plane.rawValue))
            }

            // Luminous vertical inter-layer flow beams + traveling photon pulses
            flowBeamsCanvas(at: t, activeSet: activeSet)
                .frame(width: stage.width, height: stage.height)
                .allowsHitTesting(false)
                .zIndex(10)
        }
        .frame(width: stage.width, height: stage.height)
    }

    private func isometricPlate(for plane: LayeredSpacePlane, active: Bool, dimmed: Bool) -> some View {
        let isDark = colorScheme == .dark
        let shape = RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous)
        let fillGradient = LinearGradient(
            colors: isDark
                ? [P.surfaceRaised.opacity(active ? 0.96 : 0.84), P.surfaceSunken.opacity(active ? 0.94 : 0.82)]
                : [P.surfaceRaised.opacity(active ? 0.98 : 0.90), P.surfaceBase.opacity(active ? 0.94 : 0.86)],
            startPoint: .topLeading,
            endPoint: .bottomTrailing
        )

        return ZStack {
            shape
                .fill(fillGradient)
                .overlay(
                    shape
                        .fill(plane.accent.opacity(active ? (isDark ? 0.12 : 0.08) : 0.0))
                )
                .overlay(
                    shape.strokeBorder(
                        active ? plane.accent.opacity(isDark ? 0.78 : 0.72) : (isDark ? P.glassBorder : P.hairlineStrong),
                        lineWidth: active ? 1.5 : 0.9
                    )
                )
                .overlay(
                    shape.strokeBorder(
                        LinearGradient(
                            colors: [P.glassRim.opacity(active ? 0.65 : 0.25), Color.clear],
                            startPoint: .top,
                            endPoint: .bottom
                        ),
                        lineWidth: 0.75
                    )
                )

            plateSchematic(for: plane, active: active)
                .padding(10)
        }
        .frame(width: LayeredSpacesLayout.plateSize.width, height: LayeredSpacesLayout.plateSize.height)
        .shadow(
            color: active
                ? plane.accent.opacity(isDark ? 0.24 : 0.16)
                : P.buttonShadow.opacity(isDark ? 0.55 : 0.28),
            radius: active ? 12 : 8,
            y: 6
        )
        .rotationEffect(.degrees(-24))
        .rotation3DEffect(.degrees(54), axis: (x: 1, y: 0, z: 0), perspective: 0.35)
        .opacity(dimmed ? 0.44 : (active ? 1.0 : 0.76))
        .animation(.easeOut(duration: 0.22), value: active)
        .animation(.easeOut(duration: 0.22), value: dimmed)
    }

    @ViewBuilder
    private func plateSchematic(for plane: LayeredSpacePlane, active: Bool) -> some View {
        switch plane {
        case .yourDesktop:
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 4) {
                    Circle().fill(P.cutaway.opacity(0.85)).frame(width: 5, height: 5)
                    Circle().fill(P.hold.opacity(0.85)).frame(width: 5, height: 5)
                    Circle().fill(P.landed.opacity(0.85)).frame(width: 5, height: 5)
                    Spacer()
                }
                HStack(spacing: 6) {
                    RoundedRectangle(cornerRadius: 4, style: .continuous)
                        .fill(active ? P.sky.opacity(0.22) : P.glassWell)
                        .overlay(
                            RoundedRectangle(cornerRadius: 4, style: .continuous)
                                .strokeBorder(active ? P.sky.opacity(0.45) : P.hairline, lineWidth: 0.75)
                        )
                        .frame(width: 44, height: 42)
                    VStack(alignment: .leading, spacing: 5) {
                        RoundedRectangle(cornerRadius: 3.5, style: .continuous)
                            .fill(P.glassWell)
                            .overlay(
                                HStack(spacing: 4) {
                                    Circle().fill(P.landed).frame(width: 4, height: 4)
                                    Capsule().fill(P.hairlineStrong).frame(width: 42, height: 3.5)
                                    Spacer(minLength: 0)
                                }
                                .padding(.horizontal, 5)
                            )
                            .frame(height: 18)
                        RoundedRectangle(cornerRadius: 3.5, style: .continuous)
                            .fill(P.glassWell)
                            .overlay(
                                HStack(spacing: 4) {
                                    Circle().fill(P.sky).frame(width: 4, height: 4)
                                    Capsule().fill(P.hairlineStrong).frame(width: 34, height: 3.5)
                                    Spacer(minLength: 0)
                                }
                                .padding(.horizontal, 5)
                            )
                            .frame(height: 18)
                    }
                }
            }

        case .friends:
            ZStack {
                // Signature red ink double-loop circle on glass
                Ellipse()
                    .stroke(P.canopy.opacity(active ? 0.95 : 0.65), lineWidth: 2.0)
                    .frame(width: 54, height: 34)
                    .rotationEffect(.degrees(-8))
                    .offset(x: -18, y: 2)
                Ellipse()
                    .stroke(P.canopyHi.opacity(active ? 0.65 : 0.35), lineWidth: 1.1)
                    .frame(width: 58, height: 36)
                    .rotationEffect(.degrees(-4))
                    .offset(x: -16, y: 3)

                // Two teammate presence chips
                HStack(spacing: 4) {
                    Circle().fill(P.hold).frame(width: 6, height: 6)
                    Capsule().fill(P.hairlineStrong).frame(width: 28, height: 4)
                }
                .padding(.horizontal, 6)
                .padding(.vertical, 4)
                .background(Capsule().fill(P.glassWell))
                .offset(x: 34, y: -14)

                HStack(spacing: 4) {
                    Circle().fill(P.sky).frame(width: 6, height: 6)
                    Capsule().fill(P.hairlineStrong).frame(width: 24, height: 4)
                }
                .padding(.horizontal, 6)
                .padding(.vertical, 4)
                .background(Capsule().fill(P.glassWell))
                .offset(x: 30, y: 15)
            }

        case .lindaAI:
            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 5) {
                    HStack(spacing: 4) {
                        Circle().fill(P.landed).frame(width: 6, height: 6)
                        Capsule().fill(P.landed.opacity(0.65)).frame(width: 44, height: 4)
                    }
                    Capsule().fill(P.hairlineStrong).frame(width: 68, height: 4)
                    Capsule().fill(P.hairlineStrong.opacity(0.75)).frame(width: 50, height: 4)
                }
                .padding(8)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(P.landedSoft)
                        .overlay(
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .strokeBorder(P.landed.opacity(active ? 0.55 : 0.30), lineWidth: 0.8)
                        )
                )
                Spacer(minLength: 0)
            }

        case .unlimitedAI:
            VStack(spacing: 6) {
                HStack(spacing: 6) {
                    aiLaneChip(accent: P.prismCobalt, width: 32)
                    aiLaneChip(accent: P.prismViolet, width: 32)
                }
                RoundedRectangle(cornerRadius: 5, style: .continuous)
                    .strokeBorder(P.hairlineStrong, style: StrokeStyle(lineWidth: 0.85, dash: [3, 3]))
                    .frame(height: 18)
                    .overlay(
                        HStack(spacing: 4) {
                            Image(systemName: "plus")
                                .font(.system(size: 8, weight: .bold))
                                .foregroundStyle(P.ink3)
                            Capsule().fill(P.hairlineStrong).frame(width: 46, height: 3.5)
                        }
                    )
            }
        }
    }

    private func aiLaneChip(accent: Color, width: CGFloat) -> some View {
        HStack(spacing: 4) {
            Circle().fill(accent).frame(width: 5.5, height: 5.5)
            Capsule().fill(P.hairlineStrong).frame(width: width, height: 4)
        }
        .padding(.horizontal, 7)
        .frame(maxWidth: .infinity)
        .frame(height: 22)
        .background(
            RoundedRectangle(cornerRadius: 5, style: .continuous)
                .fill(accent.opacity(0.16))
                .overlay(
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .strokeBorder(accent.opacity(0.42), lineWidth: 0.75)
                )
        )
    }

    private func flowBeamsCanvas(at t: Double, activeSet: Set<LayeredSpacePlane>) -> some View {
        Canvas { ctx, size in
            let focused = focusedPlane
            for beam in LayeredSpacesLayout.beams {
                let progress: Double?
                if let focused {
                    progress = (beam.from == focused || beam.to == focused) ? 0.62 : nil
                } else {
                    progress = beam.progress(at: t)
                }
                guard let u = progress else { continue }

                let x = size.width * beam.xFraction
                let yStart = LayeredSpacesLayout.centerY(for: beam.from)
                let yEnd = LayeredSpacesLayout.centerY(for: beam.to)
                let yHead = yStart + (yEnd - yStart) * CGFloat(u)
                let toneColor = beam.tone.color

                // Soft luminous glow shaft
                var shaft = Path()
                shaft.move(to: CGPoint(x: x, y: yStart))
                shaft.addLine(to: CGPoint(x: x, y: yEnd))
                ctx.stroke(
                    shaft,
                    with: .linearGradient(
                        Gradient(colors: [
                            toneColor.opacity(0.08),
                            toneColor.opacity(0.32),
                            toneColor.opacity(0.08),
                        ]),
                        startPoint: CGPoint(x: x, y: yStart),
                        endPoint: CGPoint(x: x, y: yEnd)
                    ),
                    style: StrokeStyle(lineWidth: 4.5, lineCap: .round)
                )

                // Crisp core filament
                ctx.stroke(
                    shaft,
                    with: .linearGradient(
                        Gradient(colors: [
                            toneColor.opacity(0.22),
                            toneColor.opacity(0.92),
                            toneColor.opacity(0.22),
                        ]),
                        startPoint: CGPoint(x: x, y: yStart),
                        endPoint: CGPoint(x: x, y: yEnd)
                    ),
                    style: StrokeStyle(lineWidth: 1.4, lineCap: .round)
                )

                // Traveling photon bead + soft outer halo
                let haloRect = CGRect(x: x - 7, y: yHead - 7, width: 14, height: 14)
                ctx.fill(Path(ellipseIn: haloRect), with: .color(toneColor.opacity(0.32)))
                let beadRect = CGRect(x: x - 3, y: yHead - 3, width: 6, height: 6)
                ctx.fill(Path(ellipseIn: beadRect), with: .color(P.emblemInk))
                ctx.stroke(Path(ellipseIn: beadRect), with: .color(toneColor.opacity(0.9)), lineWidth: 1.1)

                // Foreshortened elliptical landing flare on the receiving plane
                let flareAlpha = u > 0.72 ? 0.55 : 0.25
                let landingRect = CGRect(x: x - 9, y: yEnd - 4, width: 18, height: 8)
                ctx.fill(Path(ellipseIn: landingRect), with: .color(toneColor.opacity(flareAlpha * 0.45)))
                ctx.stroke(Path(ellipseIn: landingRect), with: .color(toneColor.opacity(flareAlpha)), lineWidth: 0.9)
            }
        }
    }

    private func typographicRail(activeSet: Set<LayeredSpacePlane>) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(LayeredSpacePlane.topToBottom) { plane in
                let active = activeSet.contains(plane)
                let dimmed = !active && focusedPlane != nil
                HStack(alignment: .center, spacing: 10) {
                    RoundedRectangle(cornerRadius: 1.5, style: .continuous)
                        .fill(active ? plane.accent : P.hairlineStrong)
                        .frame(width: 2.5, height: active ? 26 : 16)

                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 6) {
                            Text(plane.badge)
                                .font(.system(size: 10.5, weight: .bold, design: .monospaced))
                                .foregroundStyle(active ? plane.accent : P.ink3)
                            Text(plane.title)
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundStyle(active ? P.ink : P.ink2)
                                .lineLimit(1)
                        }
                        Text(plane.subtitle)
                            .font(.system(size: 11.5))
                            .foregroundStyle(active ? P.ink2 : P.ink3)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 0)
                }
                .frame(height: LayeredSpacesLayout.rowHeight)
                .contentShape(Rectangle())
                .opacity(dimmed ? 0.50 : 1.0)
                .onHover { isOver in
                    hoveredPlane = isOver ? plane : (hoveredPlane == plane ? nil : hoveredPlane)
                }
                .onTapGesture {
                    selectedPlane = (selectedPlane == plane) ? nil : plane
                }
                .animation(.easeOut(duration: 0.18), value: active)
            }
        }
        .padding(.top, LayeredSpacesLayout.railTopPadding)
        .padding(.bottom, 16)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// Interactive Lightspeed Proof contrasting `xdive` (instant sub-second voice/prewarmed execution
/// + parallel agents) vs traditional copy-paste cloud chatbots — zero wall of text, pure visceral
/// visual proof (`reduceMotion`-safe and static-shot-safe!).
struct LightspeedProofView: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.onboardingStatic) private var isStatic
    @ViewState private var cycleEpoch: Date = Date()
    @ViewState private var replayHover = false

    private let cycleDuration: Double = 4.6

    /// Decisive visual moment (1.65 s into a 4.6 s cycle):
    /// `xdive` has finished cleanly in 0.3 s across Hear/Plan/Act while copy-paste chat is still switching tabs.
    private static let staticSnapshotPhase: Double = 1.65

    private func elapsed(at date: Date) -> Double {
        if reduceMotion || isStatic { return Self.staticSnapshotPhase }
        let raw = max(0, date.timeIntervalSince(cycleEpoch))
        return raw.truncatingRemainder(dividingBy: cycleDuration)
    }

    var body: some View {
        let paused = reduceMotion || isStatic
        return TimelineView(.animation(minimumInterval: 1.0 / 60, paused: paused)) { ctx in
            let t = elapsed(at: ctx.date)
            proofCard(at: t)
        }
    }

    private func proofCard(at t: Double) -> some View {
        // xdive finishes in 0.35s with smooth ease-out cubic deceleration; parallel micro-lanes fire together.
        let xdiveRaw = min(1.0, max(0.0, t / 0.36))
        let xdiveProgress = 1.0 - pow(1.0 - xdiveRaw, 3.0)
        let xdiveDone = xdiveRaw >= 0.99

        // Traditional copy-paste chatbot crawls through 4 tedious manual stages over ~4.2s.
        let legacyProgress = min(0.86, max(0.04, t / 4.8))
        let legacyStage: String = {
            if t < 1.0 { return "Screenshot…" }
            if t < 2.2 { return "Switch tab…" }
            if t < 3.4 { return "Paste & wait…" }
            return "Still typing…"
        }()

        let prismGradient = LinearGradient(
            colors: [P.hold, P.canopyHi, P.sky, P.landed],
            startPoint: .leading,
            endPoint: .trailing
        )

        let barH: CGFloat = 14
        let rowH: CGFloat = 24
        let bleedLeft: CGFloat = 24
        let bleedRight: CGFloat = 24
        let bleedY: CGFloat = 20

        return VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 8) {
                Text("Lightspeed")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(P.ink2)
                Spacer(minLength: 6)
                Button {
                    cycleEpoch = Date()
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "bolt.fill")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(P.landed)
                        Text("50× faster")
                            .font(.system(size: 11.5, weight: .semibold).monospacedDigit())
                            .foregroundStyle(P.ink)
                    }
                    .padding(.horizontal, 10)
                    .frame(height: 24)
                    .glassControlFace(elevated: true, hovered: replayHover, cornerRadius: Theme.Radius.chip)
                }
                .buttonStyle(TactilePressStyle())
                .onHover { replayHover = $0 }
                .accessibilityHidden(true)
            }

            // Lane 1: xdive — luminous prismatic gradient bar with unclipped outer bloom
            // and trailing right-edge fade starting past 65% width.
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 12) {
                    Text("xdive")
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(P.ink)
                        .frame(width: 96, alignment: .leading)

                    GeometryReader { geo in
                        let fullW = max(24, geo.size.width)
                        let beamW = max(24, fullW * CGFloat(xdiveProgress))
                        let totalW = beamW + bleedLeft + bleedRight
                        let totalH = barH + bleedY * 2
                        let fadeStart = (bleedLeft + beamW * 0.65) / totalW
                        let fadeMid = (bleedLeft + beamW * 0.85) / totalW
                        let fadeEnd = (bleedLeft + beamW) / totalW
                        let beamFadeMask = LinearGradient(
                            stops: [
                                .init(color: .black, location: 0.0),
                                .init(color: .black, location: fadeStart),
                                .init(color: .black.opacity(0.42), location: fadeMid),
                                .init(color: .clear, location: fadeEnd),
                                .init(color: .clear, location: 1.0),
                            ],
                            startPoint: .leading,
                            endPoint: .trailing
                        )

                        ZStack(alignment: .leading) {
                            // Soft ambient outer bloom — generous padding prevents left/top/bottom clipping
                            Capsule()
                                .fill(prismGradient)
                                .frame(width: beamW, height: barH)
                                .opacity(0.38)
                                .blur(radius: 6)

                            // Single sleek luminous prismatic gradient bar
                            Capsule()
                                .fill(prismGradient)
                                .overlay(
                                    Capsule()
                                        .fill(
                                            LinearGradient(
                                                colors: [Color.white.opacity(0.28), Color.clear],
                                                startPoint: .top,
                                                endPoint: .bottom
                                            )
                                        )
                                )
                                .frame(width: beamW, height: barH)
                        }
                        .padding(.leading, bleedLeft)
                        .padding(.trailing, bleedRight)
                        .padding(.vertical, bleedY)
                        .frame(width: totalW, height: totalH, alignment: .leading)
                        .mask(beamFadeMask)
                        .offset(x: -bleedLeft, y: -(totalH - rowH) / 2)
                    }
                    .frame(height: rowH)

                    HStack(spacing: 4) {
                        if xdiveDone {
                            Image(systemName: "checkmark.circle.fill")
                                .font(.system(size: 11.5, weight: .bold))
                                .foregroundStyle(P.landed)
                        }
                        Text(xdiveDone ? "0.3 s" : String(format: "%.1f s", t))
                            .font(.system(size: 12, weight: .semibold).monospacedDigit())
                            .foregroundStyle(xdiveDone ? P.landed : P.ink)
                    }
                    .frame(width: 62, alignment: .trailing)
                }

                // Lane 2: Copy-paste AI — solid gray capsule all the way to its rounded right edge (no fade).
                HStack(spacing: 12) {
                    Text("Copy-paste AI")
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(P.ink3)
                        .frame(width: 96, alignment: .leading)

                    GeometryReader { geo in
                        let fullW = max(24, geo.size.width)
                        let grayW = max(32, fullW * CGFloat(legacyProgress))
                        ZStack(alignment: .leading) {
                            Capsule()
                                .fill(P.ink3.opacity(0.36))
                                .frame(width: grayW, height: barH)

                            Text(legacyStage)
                                .font(.system(size: 10, weight: .medium))
                                .foregroundStyle(P.ink2)
                                .padding(.leading, 9)
                                .lineLimit(1)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .frame(height: rowH)
                    }
                    .frame(height: rowH)

                    Text("~18 s")
                        .font(.system(size: 12, weight: .medium).monospacedDigit())
                        .foregroundStyle(P.ink3)
                        .frame(width: 62, alignment: .trailing)
                }
            }
        }
        .padding(.vertical, 4)
        .accessibilityElement(children: .ignore)
        .obLabel("Lightspeed comparison: xdive finishes in 0.3 seconds compared to about 18 seconds in copy-paste AI.")
    }
}

/// Liquid Glass chip on the atmospheric onboarding header band.
private struct SkyChip: View {
    let text: String
    var icon: String?
    var on = false
    var body: some View {
        HStack(spacing: 6) {
            if let icon { Image(systemName: icon).font(.system(size: 12, weight: .semibold)) }
            Text(text).font(.system(size: 12.5, weight: .semibold))
            if on { Image(systemName: "checkmark.circle.fill").font(.system(size: 12, weight: .bold)).foregroundStyle(P.landed) }
        }
        .foregroundStyle(P.ink)
        .padding(.horizontal, 12).frame(height: 30)
        .glassControlFace(elevated: true, cornerRadius: Theme.Radius.button)
        .overlay(
            RoundedRectangle(cornerRadius: Theme.Radius.button, style: .continuous)
                .strokeBorder(on ? P.landed.opacity(0.55) : Color.clear, lineWidth: 1.25)
        )
        .fixedSize()
    }
}

/// A small Liquid Glass preview window on the onboarding header band.
private struct MiniWindow<Content: View>: View {
    var width: CGFloat
    var height: CGFloat
    @ViewBuilder var content: Content
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 5) {
                Circle().fill(P.cutaway.opacity(0.85)).frame(width: 7, height: 7)
                Circle().fill(P.hold.opacity(0.85)).frame(width: 7, height: 7)
                Circle().fill(P.landed.opacity(0.85)).frame(width: 7, height: 7)
            }
            .padding(.leading, 10).padding(.top, 9)
            content.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        .frame(width: width, height: height)
        .background(RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous).fill(P.surfaceRaised))
        .overlay(RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous).strokeBorder(P.glassBorder, lineWidth: 0.75))
        .shadow(color: .black.opacity(0.18), radius: 14, y: 8)
    }
}

private func lines(_ widths: [CGFloat]) -> some View {
    VStack(alignment: .leading, spacing: 7) {
        ForEach(widths.indices, id: \.self) { i in Capsule().fill(P.hairlineStrong).frame(width: widths[i], height: 5) }
    }
}

struct ShareArt: View {
    let recipients: [String]
    let privateApp: String?
    var body: some View {
        HStack(spacing: 22) {
            ZStack {
                if privateApp != nil {
                    RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous).fill(P.stratos.opacity(0.82))
                        .frame(width: 150, height: 96).offset(x: -46, y: -18)
                    RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous).fill(P.stratos.opacity(0.82))
                        .frame(width: 120, height: 80).offset(x: 62, y: 26)
                }
                MiniWindow(width: 190, height: 112) {
                    HStack(alignment: .top, spacing: 8) {
                        RoundedRectangle(cornerRadius: 5, style: .continuous).fill(P.glassWell).frame(width: 56, height: 72)
                        lines([96, 80, 104, 60])
                    }
                    .padding(10)
                }
                Text(privateApp.map { "Only \($0)" } ?? "Your screen")
                    .font(.system(size: 11.5, weight: .semibold)).foregroundStyle(P.ink)
                    .padding(.horizontal, 10).frame(height: 22)
                    .glassControlFace(elevated: true, cornerRadius: Theme.Radius.chip)
                    .offset(y: 64)
            }
            HStack(spacing: 6) {
                ForEach(0..<5, id: \.self) { _ in Circle().fill(P.ink2.opacity(0.55)).frame(width: 4.5, height: 4.5) }
                Image(systemName: "arrowtriangle.right.fill").font(.system(size: 11)).foregroundStyle(P.ink2)
            }
            VStack(alignment: .leading, spacing: 8) {
                if recipients.isEmpty {
                    SkyChip(text: "This computer only", icon: "desktopcomputer", on: true)
                } else {
                    ForEach(recipients.prefix(3), id: \.self) { SkyChip(text: $0, icon: "building.2.fill") }
                }
            }
        }
    }
}

/// Ordered macOS permission steps guided by the animated onboarding cursor.
enum GuidedPermissionTarget: Int, CaseIterable, Equatable, Sendable {
    case accessibility = 0
    case screenRecording = 1
    case microphone = 2

    var shortTitle: String {
        switch self {
        case .accessibility: return "Act"
        case .screenRecording: return "See"
        case .microphone: return "Hear"
        }
    }

    var paneTitle: String {
        switch self {
        case .accessibility: return ControlPermission.name()
        case .screenRecording: return "Screen Recording"
        case .microphone: return "Microphone"
        }
    }

    var icon: String {
        switch self {
        case .accessibility: return "hand.tap.fill"
        case .screenRecording: return "rectangle.dashed.badge.record"
        case .microphone: return "mic.fill"
        }
    }

    var caption: String {
        switch self {
        case .accessibility: return "Flip xdive ON in Accessibility"
        case .screenRecording: return "Flip xdive ON in Screen Recording"
        case .microphone: return "Click Allow when macOS asks"
        }
    }
}

/// Deterministic geometry for the miniature macOS permission guide preview.
/// Keeps the animated guide cursor locked strictly onto the toggle / Allow control
/// (never over "Don't Allow" / Deny).
enum GuidedPermissionLayout {
    static let previewSize = CGSize(width: 288, height: 122)

    /// Toggle center inside the miniature macOS Privacy & Security list card.
    static let toggleTargetFrame = CGRect(x: 230, y: 74, width: 34, height: 20)

    /// Left "Don't Allow" button frame inside the miniature macOS Microphone dialog.
    static let micDenyButtonFrame = CGRect(x: 42, y: 80, width: 94, height: 24)

    /// Right "Allow" primary button frame inside the miniature macOS Microphone dialog.
    static let micAllowButtonFrame = CGRect(x: 152, y: 80, width: 94, height: 24)

    /// First ungranted permission in canonical setup order (`Accessibility -> Screen Recording -> Microphone`).
    static func activeTarget(for grants: [Bool]) -> GuidedPermissionTarget? {
        for target in GuidedPermissionTarget.allCases {
            let granted = target.rawValue < grants.count ? grants[target.rawValue] : false
            if !granted { return target }
        }
        return nil
    }

    /// Exact click tip coordinates for the guided cursor (always lands on the ON toggle or right-side Allow button).
    static func cursorClickPoint(for target: GuidedPermissionTarget) -> CGPoint {
        switch target {
        case .accessibility, .screenRecording:
            return CGPoint(x: toggleTargetFrame.midX + 2, y: toggleTargetFrame.midY + 1)
        case .microphone:
            return CGPoint(x: micAllowButtonFrame.midX, y: micAllowButtonFrame.midY + 1)
        }
    }

    /// Calm starting point before the cursor glides smoothly in an arc toward the target control.
    static func cursorRestPoint(for target: GuidedPermissionTarget) -> CGPoint {
        switch target {
        case .accessibility, .screenRecording:
            return CGPoint(x: 108, y: 104)
        case .microphone:
            // Starts below-right of the dialog so the flight path never even crosses "Don't Allow".
            return CGPoint(x: 248, y: 112)
        }
    }

    /// Cubic ease-out arched glide position for normalized travel progress `u` in `0...1`.
    static func cursorPosition(travelProgress u: Double, for target: GuidedPermissionTarget) -> CGPoint {
        let clamped = min(1.0, max(0.0, u))
        let eased = 1.0 - pow(1.0 - clamped, 3.0)
        let start = cursorRestPoint(for: target)
        let end = cursorClickPoint(for: target)
        let arcLift = sin(eased * .pi) * 14.0
        return CGPoint(
            x: start.x + (end.x - start.x) * CGFloat(eased),
            y: start.y + (end.y - start.y) * CGFloat(eased) - CGFloat(arcLift)
        )
    }
}

/// Vibrant, soft-cornered rounded arrow pointer for -1000 IQ guided onboarding.
struct GuidedCursorShape: Shape {
    func path(in rect: CGRect) -> Path {
        let sx = rect.width / 24.0
        let sy = rect.height / 24.0
        func pt(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
            CGPoint(x: rect.minX + x * sx, y: rect.minY + y * sy)
        }
        var p = Path()
        // Smooth rounded tip at (3.2, 2.6) flowing cleanly into a plump, friendly pointer silhouette.
        p.move(to: pt(3.2, 4.4))
        p.addQuadCurve(to: pt(5.4, 2.8), control: pt(2.6, 2.2))
        p.addLine(to: pt(19.6, 10.6))
        p.addQuadCurve(to: pt(18.8, 13.8), control: pt(21.6, 11.8))
        p.addLine(to: pt(12.6, 15.0))
        p.addQuadCurve(to: pt(11.1, 16.4), control: pt(11.6, 15.2))
        p.addLine(to: pt(9.0, 21.0))
        p.addQuadCurve(to: pt(6.0, 20.4), control: pt(7.8, 22.8))
        p.closeSubpath()
        return p
    }
}

/// Animated -1000 IQ guided permission stage: shows the exact next macOS permission step,
/// glides a vibrant rounded guide cursor cleanly to the toggle or right-side Allow button
/// (never over Don't Allow), clicks with a ripple, and flips the preview ON in sync.
struct PermissionsArt: View {
    let granted: [Bool]
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.onboardingStatic) private var isStatic
    @ViewState private var cycleEpoch: Date = Date()

    private let cycleDuration: Double = 3.2
    /// Snapshot moment right as the vibrant cursor clicks the toggle / Allow button ON.
    private static let staticSnapshotPhase: Double = 1.65

    private func phase(at date: Date) -> Double {
        if reduceMotion || isStatic { return Self.staticSnapshotPhase }
        let raw = max(0, date.timeIntervalSince(cycleEpoch))
        return raw.truncatingRemainder(dividingBy: cycleDuration)
    }

    var body: some View {
        let active = GuidedPermissionLayout.activeTarget(for: granted)
        let paused = reduceMotion || isStatic || active == nil

        return TimelineView(.animation(minimumInterval: 1.0 / 60, paused: paused)) { ctx in
            let t = phase(at: ctx.date)
            stage(active: active, t: t)
        }
        .onChange(of: granted) { _, _ in
            cycleEpoch = Date()
        }
    }

    @ViewBuilder
    private func stage(active: GuidedPermissionTarget?, t: Double) -> some View {
        HStack(spacing: 18) {
            VStack(alignment: .leading, spacing: 7) {
                ForEach(GuidedPermissionTarget.allCases, id: \.self) { step in
                    let isDone = step.rawValue < granted.count && granted[step.rawValue]
                    let isCurrent = active == step
                    stepPill(step, done: isDone, current: isCurrent)
                }
            }
            .frame(width: 184, alignment: .leading)

            if let active {
                guidedPreviewCard(for: active, t: t)
            } else {
                allAllowedCard
            }
        }
        .padding(.horizontal, 24)
    }

    private func stepPill(_ step: GuidedPermissionTarget, done: Bool, current: Bool) -> some View {
        HStack(spacing: 8) {
            Image(systemName: done ? "checkmark.circle.fill" : step.icon)
                .font(.system(size: 12.5, weight: .semibold))
                .foregroundStyle(done ? P.landed : (current ? P.canopy : P.ink3))
                .frame(width: 18)
            Text(step.paneTitle.replacingOccurrences(of: "System & App ", with: ""))
                .font(.system(size: 12, weight: (current || done) ? .semibold : .medium))
                .foregroundStyle(done ? P.ink2 : (current ? P.ink : P.ink3))
                .lineLimit(1)
            Spacer(minLength: 2)
        }
        .padding(.horizontal, 10)
        .frame(height: 30)
        .glassControlFace(elevated: current, cornerRadius: Theme.Radius.button)
        .overlay(
            RoundedRectangle(cornerRadius: Theme.Radius.button, style: .continuous)
                .strokeBorder(
                    done ? P.landed.opacity(0.45) : (current ? P.canopy.opacity(0.65) : Color.clear),
                    lineWidth: current ? 1.25 : 0.75
                )
        )
    }

    private func guidedPreviewCard(for target: GuidedPermissionTarget, t: Double) -> some View {
        // Timeline: 0.0..0.95 glide to target -> 0.95..1.20 click press -> 1.20..2.75 toggled ON + ripple -> 2.75..3.20 soft reset
        let travelU = min(1.0, max(0.0, t / 0.95))
        let isPressing = t >= 0.95 && t < 1.18
        let isFlippedOn = t >= 1.12 && t < 2.85
        let rippleProgress = (t >= 1.08 && t < 1.90) ? (t - 1.08) / 0.82 : 0.0
        let cursorPt = GuidedPermissionLayout.cursorPosition(travelProgress: travelU, for: target)
        let cursorScale: CGFloat = isPressing ? 0.86 : 1.0
        let size = GuidedPermissionLayout.previewSize

        return ZStack(alignment: .topLeading) {
            // Miniature macOS window backdrop
            RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous)
                .fill(P.surfaceRaised)
                .overlay(
                    RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous)
                        .strokeBorder(P.glassBorder, lineWidth: 0.75)
                )
                .shadow(color: .black.opacity(0.16), radius: 14, y: 7)

            if target == .microphone {
                micPromptMock(allowed: isFlippedOn, pressing: isPressing)
            } else {
                settingsToggleMock(target: target, toggledOn: isFlippedOn)
            }

            // Concentric click ripple right at the exact target control
            if rippleProgress > 0 {
                let clickPt = GuidedPermissionLayout.cursorClickPoint(for: target)
                Circle()
                    .stroke(P.landed.opacity(max(0, 1.0 - rippleProgress) * 0.85), lineWidth: 2)
                    .frame(width: 14 + CGFloat(rippleProgress) * 28, height: 14 + CGFloat(rippleProgress) * 28)
                    .position(clickPt)
            }

            // Vibrant rounded animated guide cursor (tip aligned directly onto cursorPt)
            ZStack {
                GuidedCursorShape()
                    .fill(
                        LinearGradient(
                            colors: [P.prismCobalt, P.prismViolet, P.canopyHi],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        )
                    )
                    .overlay(
                        GuidedCursorShape()
                            .stroke(Color.white.opacity(0.95), lineWidth: 1.75)
                    )
                    .shadow(color: P.canopy.opacity(0.45), radius: 6, y: 3)
            }
            .frame(width: 24, height: 24)
            .scaleEffect(cursorScale, anchor: .topLeading)
            .offset(x: cursorPt.x - 3, y: cursorPt.y - 3)
        }
        .frame(width: size.width, height: size.height)
    }

    private func settingsToggleMock(target: GuidedPermissionTarget, toggledOn: Bool) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 5) {
                Circle().fill(P.cutaway.opacity(0.85)).frame(width: 7, height: 7)
                Circle().fill(P.hold.opacity(0.85)).frame(width: 7, height: 7)
                Circle().fill(P.landed.opacity(0.85)).frame(width: 7, height: 7)
                Text("Privacy & Security › \(target.paneTitle)")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(P.ink2)
                    .lineLimit(1)
                    .padding(.leading, 4)
                Spacer()
            }
            .padding(.horizontal, 10)
            .padding(.top, 9)
            .padding(.bottom, 8)

            Rectangle().fill(P.hairline).frame(height: 0.5)

            VStack(spacing: 6) {
                // Dimmed neighbor row above so the user immediately recognizes a macOS Settings list
                HStack(spacing: 8) {
                    RoundedRectangle(cornerRadius: 4, style: .continuous)
                        .fill(P.glassWell)
                        .frame(width: 18, height: 18)
                    Capsule().fill(P.hairlineStrong).frame(width: 76, height: 5)
                    Spacer()
                    Capsule().fill(P.glassWell).frame(width: 28, height: 15)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 4)

                // Highlighted xdive row with live animated toggle matching GuidedPermissionLayout.toggleTargetFrame
                HStack(spacing: 8) {
                    XdiveMark(size: 18)
                    Text("xdive")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(P.ink)
                    Spacer()
                    ZStack(alignment: toggledOn ? .trailing : .leading) {
                        Capsule()
                            .fill(toggledOn ? P.landed : P.ink3.opacity(0.32))
                            .frame(width: 34, height: 20)
                        Circle()
                            .fill(Color.white)
                            .frame(width: 16, height: 16)
                            .padding(2)
                            .shadow(color: .black.opacity(0.18), radius: 1.5, y: 1)
                    }
                    .animation(.spring(response: 0.24, dampingFraction: 0.78), value: toggledOn)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(
                    RoundedRectangle(cornerRadius: Theme.Radius.button, style: .continuous)
                        .fill(toggledOn ? P.landedSoft : P.canopySoft)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: Theme.Radius.button, style: .continuous)
                        .strokeBorder(toggledOn ? P.landed.opacity(0.6) : P.canopy.opacity(0.45), lineWidth: 1)
                )
            }
            .padding(.horizontal, 12)
            .padding(.top, 9)
        }
    }

    private func micPromptMock(allowed: Bool, pressing: Bool) -> some View {
        let deny = GuidedPermissionLayout.micDenyButtonFrame
        let allow = GuidedPermissionLayout.micAllowButtonFrame

        return ZStack(alignment: .topLeading) {
            VStack(spacing: 5) {
                Image(systemName: allowed ? "checkmark.circle.fill" : "mic.fill")
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundStyle(allowed ? P.landed : P.canopy)
                    .frame(width: 32, height: 32)
                    .background(Circle().fill(allowed ? P.landedSoft : P.canopySoft))
                Text("\"xdive\" would like to access the microphone.")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(P.ink)
                    .multilineTextAlignment(.center)
                    .lineLimit(2)
                    .padding(.horizontal, 16)
            }
            .frame(maxWidth: .infinity)
            .padding(.top, 12)

            // Left: "Don't Allow" (explicitly un-targeted)
            Text("Don't Allow")
                .font(.system(size: 10.5, weight: .medium))
                .foregroundStyle(P.ink3)
                .frame(width: deny.width, height: deny.height)
                .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(P.glassWell))
                .position(x: deny.midX, y: deny.midY)

            // Right: "Allow" (exact guided cursor target)
            Text(allowed ? "Allowed" : "Allow")
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(P.buttonPrimaryText)
                .frame(width: allow.width, height: allow.height)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(allowed ? P.landed : P.canopy)
                )
                .scaleEffect(pressing ? 0.96 : 1.0)
                .position(x: allow.midX, y: allow.midY)
        }
    }

    private var allAllowedCard: some View {
        HStack(spacing: 12) {
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 28, weight: .semibold))
                .foregroundStyle(P.landed)
            VStack(alignment: .leading, spacing: 2) {
                Text("All 3 permissions ready")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(P.ink)
                Text("xdive can act, see, and hear — moving to Voice.")
                    .font(.system(size: 11.5))
                    .foregroundStyle(P.ink2)
            }
            Spacer(minLength: 4)
        }
        .padding(.horizontal, 16)
        .frame(width: GuidedPermissionLayout.previewSize.width, height: 74)
        .glassControlFace(elevated: true, cornerRadius: Theme.Radius.card)
        .overlay(
            RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous)
                .strokeBorder(P.landed.opacity(0.55), lineWidth: 1.25)
        )
    }
}
