import AppKit
import Foundation
import SwiftUI
import XdiveClient
import XdiveCore

// MARK: - Collectible Badges Engine

/// Deterministic real milestones earned by actual `xdive` usage (stored in local state, never fabricated).
enum CollectibleBadge: String, CaseIterable, Identifiable, Codable, Sendable {
    case firstVoice = "first_voice"
    case zeroMouseFlow = "zero_mouse_flow"
    case multiAgentConductor = "multi_agent_conductor"
    case voiceSignature = "voice_signature"
    case liveSurfaceHost = "live_surface_host"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .firstVoice: return "First Voice"
        case .zeroMouseFlow: return "Zero-Mouse Flow"
        case .multiAgentConductor: return "Multi-Agent Conductor"
        case .voiceSignature: return "Voice Signature"
        case .liveSurfaceHost: return "Live Surface Host"
        }
    }

    /// Short punchy trophy caption displayed neatly underneath each 3D sculpted medallion.
    var shortTitle: String {
        switch self {
        case .firstVoice: return "First Voice"
        case .zeroMouseFlow: return "Zero-Mouse"
        case .multiAgentConductor: return "Conductor"
        case .voiceSignature: return "Voiceprint"
        case .liveSurfaceHost: return "Live Host"
        }
    }

    var milestoneDescription: String {
        switch self {
        case .firstVoice: return "Spoke your first live command"
        case .zeroMouseFlow: return "Completed a background action without moving the cursor"
        case .multiAgentConductor: return "Worked with 3+ live agents simultaneously"
        case .voiceSignature: return "Enrolled personal voice signature"
        case .liveSurfaceHost: return "Shared a live screen surface with another computer"
        }
    }

    var symbol: String {
        switch self {
        case .firstVoice: return "waveform"
        case .zeroMouseFlow: return "square.stack.3d.up.fill"
        case .multiAgentConductor: return "person.3.fill"
        case .voiceSignature: return "person.wave.2.fill"
        case .liveSurfaceHost: return "display.2"
        }
    }

    /// Metallic jewel finish palette for unlocked 3D sculpted trophy medallions.
    var medallionColors: (highlight: Color, core: Color, deep: Color, glow: Color) {
        switch self {
        case .firstVoice:
            // Electric Cobalt & Ice Cyan
            return (
                highlight: Color(.sRGB, red: 0.62, green: 0.88, blue: 1.00, opacity: 1),
                core:      Color(.sRGB, red: 0.22, green: 0.54, blue: 0.98, opacity: 1),
                deep:      Color(.sRGB, red: 0.10, green: 0.22, blue: 0.56, opacity: 1),
                glow:      Color(.sRGB, red: 0.28, green: 0.68, blue: 1.00, opacity: 1)
            )
        case .zeroMouseFlow:
            // Iridescent Emerald & Seafoam Mint
            return (
                highlight: Color(.sRGB, red: 0.66, green: 0.98, blue: 0.88, opacity: 1),
                core:      Color(.sRGB, red: 0.14, green: 0.74, blue: 0.58, opacity: 1),
                deep:      Color(.sRGB, red: 0.06, green: 0.34, blue: 0.28, opacity: 1),
                glow:      Color(.sRGB, red: 0.18, green: 0.85, blue: 0.68, opacity: 1)
            )
        case .multiAgentConductor:
            // Champagne Gold & Warm Amber
            return (
                highlight: Color(.sRGB, red: 1.00, green: 0.92, blue: 0.64, opacity: 1),
                core:      Color(.sRGB, red: 0.90, green: 0.66, blue: 0.22, opacity: 1),
                deep:      Color(.sRGB, red: 0.48, green: 0.30, blue: 0.08, opacity: 1),
                glow:      Color(.sRGB, red: 0.96, green: 0.76, blue: 0.30, opacity: 1)
            )
        case .voiceSignature:
            // Prismatic Rose-Violet & Orchid
            return (
                highlight: Color(.sRGB, red: 1.00, green: 0.72, blue: 0.94, opacity: 1),
                core:      Color(.sRGB, red: 0.78, green: 0.34, blue: 0.76, opacity: 1),
                deep:      Color(.sRGB, red: 0.38, green: 0.12, blue: 0.46, opacity: 1),
                glow:      Color(.sRGB, red: 0.92, green: 0.42, blue: 0.84, opacity: 1)
            )
        case .liveSurfaceHost:
            // Arctic Sapphire & Liquid Silver
            return (
                highlight: Color(.sRGB, red: 0.78, green: 0.86, blue: 1.00, opacity: 1),
                core:      Color(.sRGB, red: 0.40, green: 0.48, blue: 0.92, opacity: 1),
                deep:      Color(.sRGB, red: 0.18, green: 0.20, blue: 0.50, opacity: 1),
                glow:      Color(.sRGB, red: 0.52, green: 0.62, blue: 1.00, opacity: 1)
            )
        }
    }
}

/// Real observable signals extracted from `AppState` and active profile state.
struct MembershipMilestoneSignals: Equatable, Sendable {
    var hasSpokenCommand: Bool = false
    var hasCompletedBackgroundAction: Bool = false
    var liveAgentCount: Int = 0
    var hasVoiceSignature: Bool = false
    var hasHostedLiveSurface: Bool = false
}

/// Deterministic evaluation & local persistence for unlockable collectible badges.
enum CollectibleBadgeEngine {
    static let unlockedBadgesKey = "xdive.membership.unlockedBadges"
    static let memberNumberKey = "xdive.membership.memberNumber"
    static let peakAgentsKey = "xdive.membership.peakLiveAgents"

    /// Evaluates real milestone signals and merges with previously earned badges.
    /// Never invents unlocks when signals are absent.
    static func evaluate(
        signals: MembershipMilestoneSignals,
        previouslyUnlocked: Set<CollectibleBadge> = []
    ) -> Set<CollectibleBadge> {
        var unlocked = previouslyUnlocked
        if signals.hasSpokenCommand {
            unlocked.insert(.firstVoice)
        }
        if signals.hasCompletedBackgroundAction {
            unlocked.insert(.zeroMouseFlow)
        }
        if signals.liveAgentCount >= 3 {
            unlocked.insert(.multiAgentConductor)
        }
        if signals.hasVoiceSignature {
            unlocked.insert(.voiceSignature)
        }
        if signals.hasHostedLiveSurface {
            unlocked.insert(.liveSurfaceHost)
        }
        return unlocked
    }

    static func loadUnlocked(from store: UserDefaults) -> Set<CollectibleBadge> {
        guard let raw = store.stringArray(forKey: unlockedBadgesKey) else { return [] }
        return Set(raw.compactMap(CollectibleBadge.init(rawValue:)))
    }

    static func saveUnlocked(_ badges: Set<CollectibleBadge>, to store: UserDefaults) {
        let ordered = CollectibleBadge.allCases.filter { badges.contains($0) }.map(\.rawValue)
        store.set(ordered, forKey: unlockedBadgesKey)
    }

    /// Evaluates live signals against local store, persists newly earned milestones, and returns the updated set.
    @discardableResult
    static func sync(signals: MembershipMilestoneSignals, in store: UserDefaults) -> Set<CollectibleBadge> {
        let existing = loadUnlocked(from: store)
        let peak = max(store.integer(forKey: peakAgentsKey), signals.liveAgentCount)
        if peak > store.integer(forKey: peakAgentsKey) {
            store.set(peak, forKey: peakAgentsKey)
        }
        var mergedSignals = signals
        mergedSignals.liveAgentCount = peak
        let updated = evaluate(signals: mergedSignals, previouslyUnlocked: existing)
        if updated != existing {
            saveUnlocked(updated, to: store)
        }
        return updated
    }

    /// Reads real milestone evidence directly from `AppState` and an optional `PersonProfileSummary`.
    @MainActor
    static func signals(from state: AppState, profile: PersonProfileSummary? = nil) -> MembershipMilestoneSignals {
        let hasSayStep = state.tasks.contains { task in
            task.steps.contains { step in
                step.line.lowercased().hasPrefix("say ") || step.text.lowercased().hasPrefix("heard ")
            }
        }
        let hasSpoken = hasSayStep || state.live || state.listening || (state.answer?.isEmpty == false)

        let hasBackgroundDone = state.tasks.contains { task in
            task.state == "done" && task.mode == InputMode.background.rawValue
        }

        let liveActors = state.actors.filter { !$0.id.hasPrefix("actor:claude:hist-") }.count
        let concurrentAgents = max(liveActors, state.agentNames.count)

        let voiceEnrolled = (profile?.voiceSignature.completed ?? false) || (profile?.voiceSamplesCount ?? 0) > 0

        let hostedSurface = (state.consent.accepted != nil) && (
            !state.brainURL.contains("127.0.0.1") && !state.brainURL.contains("localhost")
            || (state.captureMode == .app && !state.privateApp.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        )

        return MembershipMilestoneSignals(
            hasSpokenCommand: hasSpoken,
            hasCompletedBackgroundAction: hasBackgroundDone,
            liveAgentCount: concurrentAgents,
            hasVoiceSignature: voiceEnrolled,
            hasHostedLiveSurface: hostedSurface
        )
    }

    /// Reads or initializes the local deterministic member number (defaults to `1` → `#0001`).
    static func memberNumber(in store: UserDefaults) -> Int {
        let stored = store.integer(forKey: memberNumberKey)
        if stored >= 1 {
            return stored
        }
        store.set(1, forKey: memberNumberKey)
        return 1
    }
}

// MARK: - Holographic 3D Tilt Physics

/// Pure 3D tilt and dynamic contact-shadow math driving our Metal GPU diffraction shader.
enum HoloTiltPhysics {
    static let maxTiltDegrees: Double = 12.0
    static let perspective: CGFloat = 0.52
    static let restingLight = CGPoint(x: 0.32, y: 0.26)
    static let showcaseLight = CGPoint(x: 0.28, y: 0.22)
    static let cardSize = CGSize(width: 320, height: 200)
    static let cardCornerRadius: CGFloat = 20

    /// Clamps normalized pointer `[0, 1]²` and returns 3D rotation `(x: pitch, y: yaw)` in degrees,
    /// strictly bounded to `±maxDegrees` and zeroed when `reduceMotion` is active.
    static func tilt(
        for normalizedPoint: CGPoint,
        maxDegrees: Double = maxTiltDegrees,
        reduceMotion: Bool = false
    ) -> (x: Double, y: Double) {
        guard !reduceMotion, maxDegrees > 0 else { return (0, 0) }
        let clampedX = clamp(Double(normalizedPoint.x), min: 0.0, max: 1.0)
        let clampedY = clamp(Double(normalizedPoint.y), min: 0.0, max: 1.0)
        let rawX = (0.5 - clampedY) * 2.0 * maxDegrees
        let rawY = (clampedX - 0.5) * 2.0 * maxDegrees
        return (
            x: clamp(rawX, min: -maxDegrees, max: maxDegrees),
            y: clamp(rawY, min: -maxDegrees, max: maxDegrees)
        )
    }

    /// Dynamic drop shadow offset matching physical card elevation: `(-tiltY * 0.7, tiltX * 0.7)`.
    static func shadowOffset(tiltX: Double, tiltY: Double) -> CGSize {
        CGSize(width: -tiltY * 0.7, height: tiltX * 0.7)
    }

    static func clamp(_ value: Double, min lo: Double, max hi: Double) -> Double {
        Swift.min(hi, Swift.max(lo, value))
    }
}

// MARK: - Membership Card Data Model

struct HoloMembershipCardModel: Equatable, Sendable {
    var memberName: String
    var memberNumber: Int
    var profile: PersonProfileSummary?
    var unlockedBadges: Set<CollectibleBadge>

    var formattedMemberNumber: String {
        Self.formatMemberNumber(memberNumber)
    }

    var unlockedCount: Int {
        unlockedBadges.count
    }

    /// Deterministic `#0001`-style member number formatting (values `<= 0` normalize to `#0001`).
    static func formatMemberNumber(_ number: Int) -> String {
        let normalized = max(1, number)
        return String(format: "#%04d", normalized)
    }

    /// Builds a live model from `AppState`, optional `PersonProfileSummary`, and local defaults store.
    @MainActor
    static func build(
        from state: AppState,
        profile: PersonProfileSummary? = nil,
        store: UserDefaults = AppState.store
    ) -> HoloMembershipCardModel {
        let signals = CollectibleBadgeEngine.signals(from: state, profile: profile)
        let unlocked = CollectibleBadgeEngine.sync(signals: signals, in: store)
        let candidateName = (profile?.name ?? state.activeProfileName)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let fallbackName = NSFullUserName().trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedName = !candidateName.isEmpty ? candidateName : (!fallbackName.isEmpty ? fallbackName : "Member")
        return HoloMembershipCardModel(
            memberName: resolvedName,
            memberNumber: CollectibleBadgeEngine.memberNumber(in: store),
            profile: profile,
            unlockedBadges: unlocked
        )
    }

    /// Deterministic sample model used by `--shot holo-card` and PNG export tests.
    @MainActor
    static func previewSample(
        unlocked: Set<CollectibleBadge> = [.firstVoice, .zeroMouseFlow, .voiceSignature]
    ) -> HoloMembershipCardModel {
        let sampleProfile = ProfileSetupController.previewSample().activeProfile
        return HoloMembershipCardModel(
            memberName: sampleProfile?.name ?? "Alex Mercer",
            memberNumber: 1,
            profile: sampleProfile,
            unlockedBadges: unlocked
        )
    }
}

// MARK: - Minimalist GPU Holographic Membership Card View

/// 320×200pt luxury minimalist holographic membership card powered by our real macOS Metal GPU
/// `HoloFoil.metal` shader (ported from `dmitrykurash/holospot`'s CIE 1931 spectral diffraction,
/// Bessel thin-phase grating efficiencies, clear-coat dielectric Fresnel, and unified 3D metallic
/// embossing for the touching `X` emblem, Member Name, and `#0001`).
struct HoloMembershipCard: View {
    let model: HoloMembershipCardModel
    var isStatic: Bool = false
    var enable3DTransform: Bool = true
    var overrideLight: CGPoint? = nil
    var metalRenderScale: CGFloat = 2.0

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @ViewState private var pointer: CGPoint = HoloTiltPhysics.restingLight
    @ViewState private var isHovering: Bool = false

    private var isDark: Bool { colorScheme == .dark }

    private var activeLight: CGPoint {
        if let overrideLight { return overrideLight }
        if isStatic { return HoloTiltPhysics.showcaseLight }
        return isHovering ? pointer : HoloTiltPhysics.restingLight
    }

    private var activeTilt: (x: Double, y: Double) {
        guard enable3DTransform, !isStatic, !reduceMotion, isHovering else { return (0, 0) }
        return HoloTiltPhysics.tilt(for: pointer, reduceMotion: reduceMotion)
    }

    private var foilAwake: Double {
        if isStatic { return 0.85 }
        if reduceMotion { return 0.50 }
        if !isHovering { return 0.45 }
        let mag = sqrt(activeTilt.x * activeTilt.x + activeTilt.y * activeTilt.y) / HoloTiltPhysics.maxTiltDegrees
        return 0.55 + 0.45 * min(1.0, mag)
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: HoloTiltPhysics.cardCornerRadius, style: .continuous)
        let tilt = activeTilt
        let shadowShift = HoloTiltPhysics.shadowOffset(tiltX: tilt.x, tiltY: tilt.y)
        let primaryInk: Color = isDark
            ? Color(.sRGB, red: 0.985, green: 0.988, blue: 1.0, opacity: 0.96)
            : Color(.sRGB, red: 0.08, green: 0.085, blue: 0.105, opacity: 0.94)

        ZStack {
            // Layer 1: Real macOS Metal GPU physically-based holo.spot spectral diffraction +
            // unified 3D metallic embossing for the `xdive` wordmark, touching `X` emblem, and Member Name
            // (zero tiny corner icon box, zero `#0001` clutter).
            HoloFoilMetalSurface(
                size: HoloTiltPhysics.cardSize,
                light: activeLight,
                tiltX: tilt.x,
                tiltY: tilt.y,
                isDark: isDark,
                awake: foilAwake,
                memberName: model.memberName,
                memberNumber: "",
                renderScale: metalRenderScale
            )

            // Layer 3: Precision machined metallic rim catchlight
            shape.inset(by: 0.5)
                .stroke(
                    LinearGradient(
                        colors: [
                            Color.white.opacity(isDark ? 0.34 : 0.85),
                            Color.white.opacity(isDark ? 0.06 : 0.18),
                            Color.white.opacity(isDark ? 0.14 : 0.42),
                        ],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    ),
                    lineWidth: 0.85
                )
            shape.strokeBorder(
                isDark ? Color.white.opacity(0.14) : Color.black.opacity(0.10),
                lineWidth: 0.75
            )
        }
        .frame(width: HoloTiltPhysics.cardSize.width, height: HoloTiltPhysics.cardSize.height)
        .clipShape(shape)
        .background {
            if enable3DTransform {
                shape
                    .fill(Color.black.opacity(isDark ? 0.48 : 0.16))
                    .blur(radius: isHovering ? 18 : 13)
                    .scaleEffect(isHovering ? 0.94 : 0.91)
                    .offset(
                        x: shadowShift.width,
                        y: (isHovering ? 10 : 8) + shadowShift.height
                    )
            }
        }
        .scaleEffect(enable3DTransform && isHovering && !reduceMotion && !isStatic ? 1.022 : 1.0)
        .rotation3DEffect(
            .degrees(tilt.x),
            axis: (x: 1, y: 0, z: 0),
            perspective: HoloTiltPhysics.perspective
        )
        .rotation3DEffect(
            .degrees(tilt.y),
            axis: (x: 0, y: 1, z: 0),
            perspective: HoloTiltPhysics.perspective
        )
        .animation(
            reduceMotion || isStatic ? nil : .interactiveSpring(response: 0.22, dampingFraction: 0.72),
            value: pointer
        )
        .animation(
            reduceMotion || isStatic ? nil : .interactiveSpring(response: 0.28, dampingFraction: 0.78),
            value: isHovering
        )
        .onContinuousHover(coordinateSpace: .local) { phase in
            guard !isStatic else { return }
            switch phase {
            case .active(let location):
                let nx = HoloTiltPhysics.clamp(Double(location.x / HoloTiltPhysics.cardSize.width), min: 0, max: 1)
                let ny = HoloTiltPhysics.clamp(Double(location.y / HoloTiltPhysics.cardSize.height), min: 0, max: 1)
                pointer = CGPoint(x: nx, y: ny)
                if !isHovering { isHovering = true }
            case .ended:
                isHovering = false
                pointer = HoloTiltPhysics.restingLight
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(
            "xdive membership card for \(model.memberName), member \(model.formattedMemberNumber)"
        )
    }
}

// MARK: - 3D Dimensional Collectible Trophy Medallion

/// Sculpted smooth-cornered hexagonal/octagonal trophy coin silhouette inspired by
/// Apple Fitness+ & Game Center collectible awards.
private struct SculptedMedallionShape: InsettableShape {
    var sides: Int = 8
    var cornerRadiusRatio: CGFloat = 0.22
    var insetAmount: CGFloat = 0

    func inset(by amount: CGFloat) -> Self {
        var copy = self
        copy.insetAmount += amount
        return copy
    }

    func path(in rect: CGRect) -> Path {
        let insetRect = rect.insetBy(dx: insetAmount, dy: insetAmount)
        let count = max(3, sides)
        let center = CGPoint(x: insetRect.midX, y: insetRect.midY)
        let radius = max(1, min(insetRect.width, insetRect.height) * 0.5)
        let startAngle = -Double.pi / 2.0 + Double.pi / Double(count)

        var vertices: [CGPoint] = []
        vertices.reserveCapacity(count)
        for i in 0..<count {
            let angle = startAngle + (Double(i) / Double(count)) * (2.0 * Double.pi)
            vertices.append(CGPoint(
                x: center.x + CGFloat(cos(angle)) * radius,
                y: center.y + CGFloat(sin(angle)) * radius
            ))
        }

        var path = Path()
        for i in 0..<count {
            let prev = vertices[(i + count - 1) % count]
            let curr = vertices[i]
            let next = vertices[(i + 1) % count]

            let v1 = CGPoint(x: prev.x - curr.x, y: prev.y - curr.y)
            let v2 = CGPoint(x: next.x - curr.x, y: next.y - curr.y)
            let len1 = hypot(v1.x, v1.y)
            let len2 = hypot(v2.x, v2.y)
            let trim = min(len1, len2) * cornerRadiusRatio

            let pStart = CGPoint(x: curr.x + v1.x / len1 * trim, y: curr.y + v1.y / len1 * trim)
            let pEnd = CGPoint(x: curr.x + v2.x / len2 * trim, y: curr.y + v2.y / len2 * trim)

            if i == 0 {
                path.move(to: pStart)
            } else {
                path.addLine(to: pStart)
            }
            path.addQuadCurve(to: pEnd, control: curr)
        }
        path.closeSubpath()
        return path
    }
}

/// Interactive 3D dimensional sculpted collectible coin:
/// - Unlocked: gleaming multi-layer embossed metallic jewel coin with iridescent bevel rim,
///   diagonal specular glare, recessed enamel core, and lifted metallic glyph
/// - Locked: mysterious dark frosted/etched matte silhouette awaiting discovery
private struct CollectibleMedallionTile: View {
    let badge: CollectibleBadge
    let unlocked: Bool
    let selected: Bool
    let isDark: Bool
    let onHoverChanged: (Bool) -> Void
    let onTap: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ViewState private var hovered: Bool = false

    var body: some View {
        let coin = SculptedMedallionShape(sides: 8, cornerRadiusRatio: 0.24)
        let palette = badge.medallionColors
        let activeLift = hovered || selected

        VStack(spacing: 8) {
            ZStack {
                if unlocked {
                    // 1. Subtle jewel ambient glow beneath the coin
                    coin
                        .fill(palette.glow.opacity(isDark ? (activeLift ? 0.34 : 0.20) : (activeLift ? 0.24 : 0.14)))
                        .frame(width: 58, height: 58)
                        .blur(radius: activeLift ? 10 : 7)
                        .offset(y: 4)

                    // 2. Sculpted outer metallic coin body + 3D extruded bottom lip
                    coin
                        .fill(palette.deep)
                        .frame(width: 58, height: 58)
                        .offset(y: 2.5)
                        .shadow(color: Color.black.opacity(isDark ? 0.52 : 0.18), radius: activeLift ? 10 : 6, y: activeLift ? 6 : 4)

                    // 3. Machined iridescent beveled metallic outer rim
                    coin
                        .fill(
                            AngularGradient(
                                colors: [
                                    palette.highlight,
                                    palette.core,
                                    Color.white.opacity(0.92),
                                    palette.deep,
                                    palette.core,
                                    palette.highlight,
                                ],
                                center: .center,
                                angle: .degrees(-42)
                            )
                        )
                        .frame(width: 58, height: 58)

                    // 4. Recessed sculpted jewel enamel face
                    coin
                        .fill(
                            LinearGradient(
                                colors: [
                                    palette.highlight.opacity(0.95),
                                    palette.core,
                                    palette.deep,
                                ],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            )
                        )
                        .frame(width: 49, height: 49)

                    // 5. Diagonal liquid-glass specular sweep across the medallion face
                    coin
                        .fill(
                            LinearGradient(
                                stops: [
                                    .init(color: Color.white.opacity(0.42), location: 0.00),
                                    .init(color: Color.white.opacity(0.14), location: 0.36),
                                    .init(color: Color.clear, location: 0.54),
                                    .init(color: palette.highlight.opacity(0.22), location: 1.00),
                                ],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            )
                        )
                        .frame(width: 49, height: 49)

                    // 6. Crisp inner chamfered specular ring
                    coin
                        .strokeBorder(
                            LinearGradient(
                                colors: [
                                    Color.white.opacity(0.75),
                                    Color.white.opacity(0.10),
                                    palette.highlight.opacity(0.45),
                                ],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            ),
                            lineWidth: 1.0
                        )
                        .frame(width: 49, height: 49)

                    // 7. Outer precision specular edge catchlight
                    coin
                        .strokeBorder(
                            LinearGradient(
                                colors: [
                                    Color.white.opacity(0.78),
                                    Color.white.opacity(0.12),
                                    Color.black.opacity(0.22),
                                ],
                                startPoint: .top,
                                endPoint: .bottom
                            ),
                            lineWidth: 0.85
                        )
                        .frame(width: 58, height: 58)

                    // 8. Embossed platinum icon glyph with sculpted depth shadow
                    Image(systemName: badge.symbol)
                        .font(.system(size: 19, weight: .semibold))
                        .foregroundStyle(
                            LinearGradient(
                                colors: [
                                    Color.white,
                                    Color.white.opacity(0.86),
                                ],
                                startPoint: .top,
                                endPoint: .bottom
                            )
                        )
                        .shadow(color: palette.deep.opacity(0.70), radius: 2, y: 1.5)
                } else {
                    // Mysterious dark frosted / etched matte coin silhouette (locked)
                    coin
                        .fill(
                            LinearGradient(
                                colors: isDark
                                    ? [Color.white.opacity(0.055), Color.white.opacity(0.020)]
                                    : [Color.black.opacity(0.055), Color.black.opacity(0.025)],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            )
                        )
                        .frame(width: 58, height: 58)

                    coin
                        .strokeBorder(
                            LinearGradient(
                                colors: isDark
                                    ? [Color.white.opacity(0.14), Color.white.opacity(0.04)]
                                    : [Color.black.opacity(0.12), Color.black.opacity(0.04)],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            ),
                            lineWidth: 0.9
                        )
                        .frame(width: 58, height: 58)

                    // Recessed etched inner track
                    coin
                        .stroke(
                            isDark ? Color.white.opacity(0.08) : Color.black.opacity(0.08),
                            style: StrokeStyle(lineWidth: 0.75, dash: [2.5, 2.5])
                        )
                        .frame(width: 47, height: 47)

                    Image(systemName: badge.symbol)
                        .font(.system(size: 17, weight: .regular))
                        .foregroundStyle(isDark ? Color.white.opacity(0.22) : Color.black.opacity(0.22))
                }
            }
            .frame(width: 64, height: 64)
            .scaleEffect(activeLift && !reduceMotion ? 1.07 : 1.0)
            .offset(y: activeLift && !reduceMotion ? -2 : 0)
            .animation(reduceMotion ? nil : .spring(response: 0.24, dampingFraction: 0.72), value: activeLift)

            Text(badge.shortTitle)
                .font(.system(size: 11, weight: unlocked ? .semibold : .medium))
                .foregroundStyle(unlocked ? P.ink : P.ink3.opacity(0.75))
                .lineLimit(1)
                .minimumScaleFactor(0.85)
        }
        .frame(maxWidth: .infinity)
        .contentShape(Rectangle())
        .onHover { isOver in
            hovered = isOver
            onHoverChanged(isOver)
        }
        .onTapGesture(perform: onTap)
        .help("\(badge.title) — \(badge.milestoneDescription)")
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(badge.title): \(badge.milestoneDescription), \(unlocked ? "unlocked" : "locked")")
    }
}

// MARK: - 3× Retina PNG Exporter

enum HoloMembershipCardExporter {
    static let exportScale: CGFloat = 3.0

    /// Renders `HoloMembershipCard` at 3× Retina scale (`960×600px`) into PNG bytes for clipboard or Desktop sharing.
    @MainActor
    static func renderPNGData(
        model: HoloMembershipCardModel,
        colorScheme: ColorScheme,
        scale: CGFloat = exportScale
    ) -> Data? {
        let appearance = NSAppearance(named: colorScheme == .dark ? .darkAqua : .aqua)
        let card = HoloMembershipCard(
            model: model,
            isStatic: true,
            enable3DTransform: false,
            overrideLight: HoloTiltPhysics.showcaseLight,
            metalRenderScale: scale
        )
        .environment(\.colorScheme, colorScheme)
        .environment(\.profileShotStatic, true)

        let renderer = ImageRenderer(content: card)
        renderer.scale = scale

        var rendered: CGImage?
        (appearance ?? NSAppearance.currentDrawing()).performAsCurrentDrawingAppearance {
            rendered = renderer.cgImage
        }
        guard let cgImage = rendered else { return nil }
        return NSBitmapImageRep(cgImage: cgImage).representation(using: .png, properties: [:])
    }

    @MainActor
    @discardableResult
    static func copyToPasteboard(
        model: HoloMembershipCardModel,
        colorScheme: ColorScheme,
        pasteboard: NSPasteboard = .general
    ) -> Bool {
        guard let data = renderPNGData(model: model, colorScheme: colorScheme) else { return false }
        pasteboard.clearContents()
        pasteboard.setData(data, forType: .png)
        if let image = NSImage(data: data) {
            pasteboard.writeObjects([image])
        }
        return true
    }

    @MainActor
    static func saveToDesktop(
        model: HoloMembershipCardModel,
        colorScheme: ColorScheme,
        directory: URL? = nil
    ) -> URL? {
        guard let data = renderPNGData(model: model, colorScheme: colorScheme) else { return nil }
        let targetDir = directory
            ?? FileManager.default.urls(for: .desktopDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let safeNumber = String(format: "%04d", max(1, model.memberNumber))
        let filename = "xdive-member-\(safeNumber).png"
        let destination = targetDir.appendingPathComponent(filename)
        do {
            try FileManager.default.createDirectory(at: targetDir, withIntermediateDirectories: true)
            try data.write(to: destination, options: .atomic)
            return destination
        } catch {
            return nil
        }
    }
}

// MARK: - Membership Card Showcase Sheet & 3D Trophy Medallions

/// Pure iconic Membership Card modal:
/// - Zero header clutter above the card (no title, no "Tilt to inspect", no "local on this Mac")
/// - Front-and-center 3D Metal GPU embossed holographic metallic card
/// - Structurally identical-height, equal-width `Copy` & `Share` buttons on `TactileButtonFace`
/// - Tactile 5-medal 3D Trophy Showcase underneath with hover/tap detail reveal
struct MembershipCardSheet: View {
    let model: HoloMembershipCardModel
    var isStatic: Bool = false
    var showCloseButton: Bool = true

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @ViewState private var feedbackNote: String?
    @ViewState private var feedbackIsError = false
    @ViewState private var copiedActive = false
    @ViewState private var feedbackToken: UUID = UUID()
    @ViewState private var hoveredBadge: CollectibleBadge?
    @ViewState private var selectedBadge: CollectibleBadge?

    init(model: HoloMembershipCardModel, isStatic: Bool = false, showCloseButton: Bool = true) {
        self.model = model
        self.isStatic = isStatic
        self.showCloseButton = showCloseButton
    }

    @MainActor
    init(state: AppState, profile: PersonProfileSummary? = nil, store: UserDefaults = AppState.store) {
        self.model = HoloMembershipCardModel.build(from: state, profile: profile, store: store)
        self.isStatic = false
        self.showCloseButton = true
    }

    private var inspectedBadge: CollectibleBadge? {
        hoveredBadge ?? selectedBadge
    }

    private func triggerFeedback(_ message: String, isError: Bool = false, copiedFlash: Bool = false) {
        let token = UUID()
        feedbackToken = token
        let anim: Animation = reduceMotion
            ? .easeOut(duration: 0.16)
            : .spring(response: 0.28, dampingFraction: 0.82)
        withAnimation(anim) {
            feedbackIsError = isError
            feedbackNote = message
            copiedActive = copiedFlash
        }
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(2200))
            guard feedbackToken == token else { return }
            withAnimation(anim) {
                feedbackNote = nil
                copiedActive = false
            }
        }
    }

    var body: some View {
        let isDark = colorScheme == .dark

        ZStack(alignment: .topTrailing) {
            VStack(spacing: 20) {
                // Hero 320×200pt Metal GPU embossed holographic card — pure iconic luxury, zero clutter
                HoloMembershipCard(model: model, isStatic: isStatic)
                    .padding(.top, 4)

                // Exact card-width-aligned (154 + 12 + 154 = 320pt) structurally identical `Copy` & `Share` buttons
                VStack(spacing: 10) {
                    HStack(spacing: 12) {
                        Button {
                            let copied = HoloMembershipCardExporter.copyToPasteboard(model: model, colorScheme: colorScheme)
                            triggerFeedback(
                                copied ? "Copied to clipboard" : "Could not copy",
                                isError: !copied,
                                copiedFlash: copied
                            )
                        } label: {
                            HStack(spacing: 7) {
                                Image(systemName: copiedActive ? "checkmark" : "doc.on.doc")
                                    .font(.system(size: 12, weight: .semibold))
                                    .contentTransition(.symbolEffect(.replace))
                                Text(copiedActive ? "Copied" : "Copy")
                                    .font(.system(size: 13, weight: .semibold))
                            }
                            .foregroundStyle(P.buttonPrimaryText)
                            .frame(width: 154, height: 34)
                            .buttonFace(primary: true, pressed: false, cornerRadius: Theme.Radius.button)
                        }
                        .buttonStyle(TactilePressStyle())

                        Button {
                            if let url = HoloMembershipCardExporter.saveToDesktop(model: model, colorScheme: colorScheme) {
                                triggerFeedback("Saved \(url.lastPathComponent) to Desktop", isError: false, copiedFlash: false)
                                NSWorkspace.shared.activateFileViewerSelecting([url])
                            } else {
                                triggerFeedback("Could not save", isError: true, copiedFlash: false)
                            }
                        } label: {
                            HStack(spacing: 7) {
                                Image(systemName: "square.and.arrow.up")
                                    .font(.system(size: 12, weight: .semibold))
                                Text("Share")
                                    .font(.system(size: 13, weight: .semibold))
                            }
                            .foregroundStyle(P.ink)
                            .frame(width: 154, height: 34)
                            .buttonFace(primary: false, pressed: false, cornerRadius: Theme.Radius.button)
                        }
                        .buttonStyle(TactilePressStyle())
                    }
                    .frame(width: HoloTiltPhysics.cardSize.width)

                    ZStack {
                        if let feedbackNote {
                            ScreenLookBadgePill(
                                text: feedbackNote,
                                symbol: feedbackIsError ? "exclamationmark.triangle.fill" : "checkmark.circle.fill",
                                tone: feedbackIsError ? P.cutaway : P.landed
                            )
                            .transition(.opacity.combined(with: .scale(scale: 0.94)))
                        }
                    }
                    .frame(height: 24)
                    .animation(
                        reduceMotion ? .easeOut(duration: 0.16) : .spring(response: 0.28, dampingFraction: 0.82),
                        value: feedbackNote
                    )
                }
            }
            .padding(.horizontal, 34)
            .padding(.top, 28)
            .padding(.bottom, 26)
            .frame(width: 388)

            if showCloseButton {
                Button {
                    dismiss()
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(P.ink2)
                        .frame(width: 24, height: 24)
                        .background(
                            Circle()
                                .fill(isDark ? Color.white.opacity(0.08) : Color.black.opacity(0.06))
                        )
                }
                .buttonStyle(.plain)
                .padding(12)
                .accessibilityLabel("Close")
            }
        }
        .background(P.surface)
    }
}
