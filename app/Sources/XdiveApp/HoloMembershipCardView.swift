import AppKit
import Foundation
import ScreenLookMacChrome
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
        case .firstVoice: return "First words"
        case .zeroMouseFlow: return "No mouse needed"
        case .multiAgentConductor: return "Three AIs at once"
        case .voiceSignature: return "Your voice"
        case .liveSurfaceHost: return "Shared a screen"
        }
    }

    /// Short punchy trophy caption displayed neatly underneath each 3D sculpted medallion.
    var shortTitle: String {
        switch self {
        case .firstVoice: return "First words"
        case .zeroMouseFlow: return "No mouse"
        case .multiAgentConductor: return "Three at once"
        case .voiceSignature: return "Your voice"
        case .liveSurfaceHost: return "Shared"
        }
    }

    var milestoneDescription: String {
        switch self {
        case .firstVoice: return "You talked to an AI for the first time"
        case .zeroMouseFlow: return "An AI did something for you without touching your mouse"
        case .multiAgentConductor: return "You worked with three AIs at once"
        case .voiceSignature: return "xdive learned your voice"
        case .liveSurfaceHost: return "You showed your screen to somebody on another computer"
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
    var memberNumber: Int?
    var profile: PersonProfileSummary?
    var unlockedBadges: Set<CollectibleBadge>
    /// Only ethös confirms membership; never invented locally on this Mac.
    var ethosState: EthosMemberState = .signedOut

    var isConfirmedMember: Bool {
        ethosState.isConfirmedMember
    }

    var formattedMemberNumber: String? {
        memberNumber.map(Self.formatMemberNumber)
    }

    var unlockedCount: Int {
        unlockedBadges.count
    }

    /// Deterministic `#0001`-style member number formatting (values `<= 0` normalize to `#0001`).
    static func formatMemberNumber(_ number: Int) -> String {
        let normalized = max(1, number)
        return String(format: "#%04d", normalized)
    }

    /// Builds a live model from `AppState`, reflecting only what ethös has actually confirmed.
    @MainActor
    static func build(
        from state: AppState,
        profile: PersonProfileSummary? = nil,
        store: UserDefaults = AppState.store
    ) -> HoloMembershipCardModel {
        let signals = CollectibleBadgeEngine.signals(from: state, profile: profile)
        let unlocked = CollectibleBadgeEngine.sync(signals: signals, in: store)
        let ethosState = state.ethosAuth.membership
        return HoloMembershipCardModel(
            memberName: ethosState.isConfirmedMember ? (state.ethosAuth.memberName ?? "ethös member") : "",
            memberNumber: nil,
            profile: profile,
            unlockedBadges: unlocked,
            ethosState: ethosState
        )
    }

    /// Deterministic sample model used by `--shot holo-card` and PNG export tests.
    @MainActor
    static func previewSample(
        unlocked: Set<CollectibleBadge> = [.firstVoice, .zeroMouseFlow, .voiceSignature],
        ethosState: EthosMemberState = .member(confirmedAt: nil)
    ) -> HoloMembershipCardModel {
        let sampleProfile = ProfileSetupController.previewSample().activeProfile
        return HoloMembershipCardModel(
            memberName: ethosState.isConfirmedMember ? "ethös member" : "",
            memberNumber: nil,
            profile: sampleProfile,
            unlockedBadges: unlocked,
            ethosState: ethosState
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
            model.formattedMemberNumber.map { "ethös membership card, \($0)" }
                ?? "ethös membership card"
        )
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
        let filename = model.memberNumber.map { String(format: "xdive-member-%04d.png", max(1, $0)) } ?? "xdive-member.png"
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
    @ObservedObject private var liveAuth: EthosAuthController
    private let readsLiveAuth: Bool
    var isStatic: Bool = false
    var showCloseButton: Bool = true

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @ViewState private var feedbackNote: String?
    @ViewState private var feedbackIsError = false
    @ViewState private var copiedActive = false
    @ViewState private var feedbackToken: UUID = UUID()

    @MainActor
    init(model: HoloMembershipCardModel, isStatic: Bool = false, showCloseButton: Bool = true) {
        self.model = model
        self._liveAuth = ObservedObject(wrappedValue: EthosAuthController.preview(state: model.ethosState))
        self.readsLiveAuth = false
        self.isStatic = isStatic
        self.showCloseButton = showCloseButton
    }

    @MainActor
    init(state: AppState, profile: PersonProfileSummary? = nil, store: UserDefaults = AppState.store) {
        self.model = HoloMembershipCardModel.build(from: state, profile: profile, store: store)
        self._liveAuth = ObservedObject(wrappedValue: state.ethosAuth)
        self.readsLiveAuth = true
        self.isStatic = false
        self.showCloseButton = true
    }

    private var effectiveState: EthosMemberState {
        readsLiveAuth ? liveAuth.membership : model.ethosState
    }

    private var effectiveModel: HoloMembershipCardModel {
        var copy = model
        copy.ethosState = effectiveState
        if effectiveState.isConfirmedMember {
            if readsLiveAuth, let name = liveAuth.memberName { copy.memberName = name }
            else if copy.memberName.isEmpty { copy.memberName = "ethös member" }
        } else {
            copy.memberName = ""
            copy.memberNumber = nil
        }
        return copy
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
        let active = effectiveModel
        ZStack(alignment: .topTrailing) {
            VStack(spacing: 20) {
                if active.isConfirmedMember {
                    HoloMembershipCard(model: active, isStatic: isStatic)

                    HStack(spacing: ScreenLookControlMetrics.gap) {
                        ScreenLookTactileButton(
                            title: copiedActive ? "Copied" : "Copy",
                            symbol: copiedActive ? "checkmark" : "doc.on.doc",
                            variant: .primary,
                            fillsWidth: true
                        ) {
                            let copied = HoloMembershipCardExporter.copyToPasteboard(model: active, colorScheme: colorScheme)
                            triggerFeedback(
                                copied ? "Copied to clipboard" : "Could not copy",
                                isError: !copied,
                                copiedFlash: copied
                            )
                        }

                        ScreenLookTactileButton(
                            title: "Share",
                            symbol: "square.and.arrow.up",
                            variant: .secondary,
                            fillsWidth: true
                        ) {
                            if let url = HoloMembershipCardExporter.saveToDesktop(model: active, colorScheme: colorScheme) {
                                triggerFeedback("Saved \(url.lastPathComponent) to Desktop", isError: false, copiedFlash: false)
                                NSWorkspace.shared.activateFileViewerSelecting([url])
                            } else {
                                triggerFeedback("Could not save", isError: true, copiedFlash: false)
                            }
                        }
                    }
                    .frame(width: HoloTiltPhysics.cardSize.width)
                    if readsLiveAuth {
                        if !liveAuth.state.isConfirmedMember {
                            Text(liveAuth.state.inviteLine).font(T.caption).foregroundStyle(P.ink2)
                                .frame(width: HoloTiltPhysics.cardSize.width)
                        }
                        HStack(spacing: ScreenLookControlMetrics.gap) {
                            if !liveAuth.state.isConfirmedMember {
                                ScreenLookTactileButton(title: "Try again", variant: .secondary) { runEthosStateAction(liveAuth) }
                            }
                            ScreenLookTactileButton(title: "Sign out", variant: .subtle) { liveAuth.signOut() }
                        }
                    }
                } else {
                    VStack(spacing: 14) {
                        Image(systemName: effectiveState.symbol)
                            .font(.system(size: 28, weight: .medium))
                            .foregroundStyle(P.ink2)
                        Text(effectiveState == .notAMember ? "No ethös membership" : "Sign in to ethös")
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundStyle(P.ink)
                        Text(effectiveState == .signedOut
                            ? "Your card appears once ethös confirms your membership."
                            : effectiveState.settingsSubtitle)
                            .font(T.callout)
                            .foregroundStyle(P.ink2)
                            .multilineTextAlignment(.center)
                            .fixedSize(horizontal: false, vertical: true)
                        if let actionTitle = effectiveState.actionTitle {
                            ScreenLookTactileButton(
                                title: actionTitle,
                                symbol: effectiveState == .notAMember ? "arrow.up.right" : (effectiveState == .waitingForBrowser ? nil : "globe"),
                                variant: effectiveState == .waitingForBrowser || effectiveState == .notAMember ? .secondary : .primary,
                                isBusy: effectiveState == .waitingForBrowser && !isStatic
                            ) {
                                runEthosStateAction(liveAuth)
                            }
                        }
                    }
                    .frame(width: HoloTiltPhysics.cardSize.width)
                    .padding(.vertical, 24)
                }
            }
            .padding(34)
            .overlay(alignment: .bottom) {
                if let feedbackNote {
                    StatusPill(
                        feedbackNote,
                        symbol: feedbackIsError ? "exclamationmark.triangle.fill" : "checkmark.circle.fill",
                        tone: feedbackIsError ? P.cutaway : P.landed
                    )
                    .frame(height: 34)
                    .transition(.opacity.combined(with: .scale(scale: 0.94)))
                }
            }

            if showCloseButton {
                ScreenLookTactileButton(
                    symbol: "xmark",
                    variant: .subtle,
                    accessibilityLabelText: "Close"
                ) {
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)
                .padding(12)
            }
        }
        .background(P.surface)
    }
}
