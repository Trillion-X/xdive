import AppKit
import SwiftUI
import XdiveCore

/// Legacy geometric teardrop shape retained only for backward symbol compatibility.
public struct DropShape: Shape {
    public init() {}
    public func path(in rect: CGRect) -> Path {
        let k = rect.width / 28
        func p(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: rect.minX + x * k, y: rect.minY + y * k) }
        var path = Path()
        path.move(to: p(3, 3))
        path.addLine(to: p(18.43, 7.34))
        let c = p(16, 16)
        let a0 = atan2(7.34 - 16, 18.43 - 16)
        let a1 = atan2(18.43 - 16, 7.34 - 16)
        path.addArc(center: c, radius: 9 * k, startAngle: .radians(a0), endAngle: .radians(a1), clockwise: false)
        path.closeSubpath()
        return path
    }
}

/// Inner micro-glyph: pause bars, check or "!" when a non-listening state needs a clear icon.
struct BuddyGlyph: View {
    let state: BuddyState
    var body: some View {
        Group {
            switch state {
            case .paused, .waiting:
                HStack(spacing: 2.2) {
                    RoundedRectangle(cornerRadius: 0.8).frame(width: 2.0, height: 6.5)
                    RoundedRectangle(cornerRadius: 0.8).frame(width: 2.0, height: 6.5)
                }
            case .error:
                Text("!").font(.system(size: 10, weight: .heavy))
            case .done:
                Image(systemName: "checkmark").font(.system(size: 7.5, weight: .heavy))
            default:
                EmptyView()
            }
        }
        .foregroundStyle(Theme.Palette.ink)
        .transition(.scale.combined(with: .opacity))
    }
}

/// On-screen companion presence — Trillion X Liquid Glass + LivingSignal halo.
/// Renders the canonical hollow multi-strand `LivingOrbView` when listening/active, and a calm dimensional
/// prismatic Liquid Glass micro-beacon at rest.
public struct BuddyView: View {
    public let state: BuddyState
    public var micLevel: Double = 0
    public var micBands: [Double] = []
    public var time: Double = 0
    public var breath: Double = 0
    public var burst: Double? = nil  // seconds since a done burst started

    public init(state: BuddyState, micLevel: Double = 0, micBands: [Double] = [], time: Double = 0, breath: Double = 0, burst: Double? = nil) {
        self.state = state
        self.micLevel = micLevel
        self.micBands = micBands
        self.time = time
        self.breath = breath
        self.burst = burst
    }

    private var stateAccent: Color {
        switch state {
        case .waiting, .paused: return Theme.Palette.hold
        case .error: return Theme.Palette.cutaway
        case .done: return Theme.Palette.landed
        case .listening, .working, .thinking: return Theme.Palette.canopy
        case .idle: return Theme.Palette.prismCobalt
        }
    }

    public var body: some View {
        let reduce = Theme.Motion.reduce
        let level: Double = {
            switch state {
            case .listening:
                return LivingSignalMath.clamp01(micLevel)
            case .working, .thinking:
                return 0.24
            default:
                return 0.0
            }
        }()
        let bands: [Double] = {
            if state == .listening && !micBands.isEmpty {
                return micBands.map(LivingSignalMath.clamp01)
            }
            guard level > 0 else { return Array(repeating: 0.0, count: 12) }
            return (0..<12).map { i in
                let spread = 1.0 - abs(Double(i) - 5.5) / 6.5
                return LivingSignalMath.clamp01(level * (0.65 + 0.35 * spread))
            }
        }()
        ZStack {
            if let b = burst, b < 0.6 {
                Circle()
                    .stroke(Theme.Palette.landed.opacity(0.65 * (1 - b / 0.6)), lineWidth: 1.5)
                    .frame(width: 24, height: 24)
                    .scaleEffect(0.7 + 1.5 * (b / 0.6))
            }

            if state == .listening || state == .thinking || state == .working {
                // Canonical hollow ~20-thread prismatic silk halo — no solid disk, no legacy red drop.
                LivingOrbView(
                    level: level,
                    bands: bands,
                    time: time,
                    strandCount: 16,
                    strength: state == .listening ? 0.92 : 0.74,
                    reduceMotion: reduce
                )
                .frame(width: 32, height: 32)
            } else {
                // Calm dimensional Liquid Glass micro-orb at rest / waiting / done / error.
                Circle()
                    .fill(.ultraThinMaterial)
                    .frame(width: 22, height: 22)
                    .overlay(
                        Circle()
                            .stroke(
                                LinearGradient(
                                    colors: [
                                        Theme.Palette.prismWarm.opacity(0.55),
                                        stateAccent.opacity(0.70),
                                        Theme.Palette.prismCobalt.opacity(0.50),
                                    ],
                                    startPoint: .topLeading,
                                    endPoint: .bottomTrailing
                                ),
                                lineWidth: 1.25
                            )
                    )
                    .shadow(color: stateAccent.opacity(0.28), radius: 7, y: 2)
            }

            BuddyGlyph(state: state)
        }
        .frame(width: 32, height: 32)
        .accessibilityHidden(true)
    }
}

/// Borderless tonal Liquid Glass surface helper shared across overlay pills and floating screen-layer cards.
private struct LiquidOverlaySurface<S: InsettableShape>: ViewModifier {
    let shape: S
    let material: Material
    let radius: CGFloat

    func body(content: Content) -> some View {
        content
            .background {
                ZStack {
                    shape.fill(material)
                    shape.fill(Theme.Palette.popoverGlassBacking.opacity(0.76))
                }
            }
            .overlay(alignment: .top) {
                LinearGradient(
                    colors: [
                        Color.clear,
                        Theme.Palette.glassRim.opacity(0.85),
                        Color.clear,
                    ],
                    startPoint: .leading,
                    endPoint: .trailing
                )
                .frame(height: 0.75)
                .padding(.horizontal, max(8, radius * 0.6))
                .allowsHitTesting(false)
            }
            .overlay(
                shape
                    .strokeBorder(Theme.Palette.glassBorder, lineWidth: 0.75)
                    .allowsHitTesting(false)
            )
            .clipShape(shape)
            .shadow(color: Color.black.opacity(0.18), radius: 14, y: 6)
    }
}

/// The one xdive voice wave, drawn from a real microphone level and its 12 bands: the menu,
/// the floating pill and the hover card all show this. Dead still when silent, and paused then.
public struct VoiceWaveView: View {
    public var level: Double
    public var bands: [Double]
    public var active: Bool
    public var compact: Bool
    /// Draws a fixed mid-speech frame, for pictures and Reduce Motion.
    public var frozen: Bool

    public init(level: Double, bands: [Double], active: Bool = true, compact: Bool = true, frozen: Bool = false) {
        self.level = level
        self.bands = bands
        self.active = active
        self.compact = compact
        self.frozen = frozen
    }

    public var body: some View {
        let heard = level > 0.001
        let still = Theme.Motion.reduce
        TimelineView(.animation(paused: still || frozen || !heard)) { ctx in
            CenterWaveView(
                signal: signal(heard: heard),
                colors: LivingSignalPalette.screenLookPrism,
                active: active,
                compact: compact,
                time: still ? 0 : (frozen ? 1.45 : (heard ? ctx.date.timeIntervalSinceReferenceDate : 0)),
                reduceMotion: still,
                preSmoothed: !frozen
            )
        }
    }

    private func signal(heard: Bool) -> [Double] {
        if frozen && active && level < LivingSignalTokens.silenceThreshold {
            return BuddyModel.fallbackBands(for: 0.45)
        }
        return heard ? bands : Array(repeating: 0, count: AudioSignalMeter.bandCount)
    }
}

/// The floating pill's wave. Subscribes to `AudioSignalMeter` itself so voice updates never
/// re-evaluate the outer overlay or its drag gesture.
public struct FloatingListeningWaveView: View {
    @ObservedObject public var meter: AudioSignalMeter

    public init(meter: AudioSignalMeter) {
        self.meter = meter
    }

    public var body: some View {
        VoiceWaveView(level: meter.level, bands: meter.bands)
            .frame(width: 84, height: 22)
    }
}

/// Floating Liquid Glass status capsule under the companion:
/// Shows a compact living wave when listening (zero redundant "Listening" text),
/// a clean resume-talking waveform action when paused, or calm state text + quiet stop control while working/thinking.
public struct LabelPill: View {
    public static let pausedResumeSymbol = "waveform"

    public let state: BuddyState
    public let text: String
    public var time: Double = 0
    public var micLevel: Double = 0
    public var micBands: [Double] = []
    public var audioMeter: AudioSignalMeter? = nil
    public var speakerName: String? = nil
    public var speakerVerified: Bool = false
    public var heardVoiceActive: Bool = false
    public var onStop: () -> Void
    public var onResume: (() -> Void)?

    public init(
        state: BuddyState,
        text: String,
        time: Double = 0,
        micLevel: Double = 0,
        micBands: [Double] = [],
        audioMeter: AudioSignalMeter? = nil,
        speakerName: String? = nil,
        speakerVerified: Bool = false,
        heardVoiceActive: Bool = false,
        onStop: @escaping () -> Void,
        onResume: (() -> Void)? = nil
    ) {
        self.state = state
        self.text = text
        self.time = time
        self.micLevel = micLevel
        self.micBands = micBands
        self.audioMeter = audioMeter
        self.speakerName = speakerName
        self.speakerVerified = speakerVerified
        self.heardVoiceActive = heardVoiceActive
        self.onStop = onStop
        self.onResume = onResume
    }

    private var resolvedText: String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty { return trimmed }
        return state == .paused ? "Paused" : state.word
    }

    public var body: some View {
        let reduce = Theme.Motion.reduce
        let level = LivingSignalMath.clamp01(micLevel)
        let bands: [Double] = {
            if !micBands.isEmpty {
                return micBands.map(LivingSignalMath.clamp01)
            }
            guard level > 0 else { return Array(repeating: 0.0, count: 12) }
            return (0..<12).map { i in
                let spread = 1.0 - abs(Double(i) - 5.5) / 6.5
                return LivingSignalMath.clamp01(level * (0.65 + 0.35 * spread))
            }
        }()

        HStack(spacing: 8) {
            if state == .listening {
                if speakerVerified {
                    Circle()
                        .fill(Theme.Palette.landed)
                        .frame(width: 6, height: 6)
                        .accessibilityLabel(speakerName.map { "Verified voice: \($0)" } ?? "Verified voice")
                }
                if let audioMeter {
                    FloatingListeningWaveView(meter: audioMeter)
                } else {
                    CenterWaveView(
                        signal: bands,
                        accent: Theme.Palette.canopy,
                        active: true,
                        compact: true,
                        time: time,
                        reduceMotion: reduce
                    )
                    .frame(width: 84, height: 22)
                }
            } else {
                HStack(spacing: 5) {
                    Circle()
                        .fill(state.dot)
                        .frame(width: 6, height: 6)
                    if heardVoiceActive || speakerVerified {
                        Image(systemName: speakerVerified ? "checkmark.seal.fill" : "waveform")
                            .font(.system(size: 9.5, weight: .semibold))
                            .foregroundStyle(speakerVerified ? Theme.Palette.landed : Theme.Palette.canopy)
                            .accessibilityHidden(true)
                    }
                }
                labelText
            }
            if state == .paused {
                Button(action: { (onResume ?? onStop)() }) {
                    ZStack {
                        Circle().fill(Theme.Palette.canopySoft)
                        Image(systemName: Self.pausedResumeSymbol)
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(Theme.Palette.canopy)
                    }
                    .frame(width: 20, height: 20)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Resume talking")
            } else {
                Button(action: onStop) {
                    ZStack {
                        Circle().fill(Theme.Palette.ink.opacity(0.08))
                        RoundedRectangle(cornerRadius: 1.5, style: .continuous)
                            .fill(Theme.Palette.ink.opacity(0.85))
                            .frame(width: 6.5, height: 6.5)
                    }
                    .frame(width: 18, height: 18)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Stop task")
            }
        }
        .padding(.leading, 10)
        .padding(.trailing, 5)
        .frame(height: state == .listening ? 30 : 28)
        .modifier(LiquidOverlaySurface(shape: Capsule(), material: .ultraThinMaterial, radius: state == .listening ? 15 : 14))
        .contentShape(Capsule())
        .fixedSize()
        .accessibilityElement(children: .combine)
        .accessibilityLabel("xdive, \(resolvedText)")
    }

    @ViewBuilder var labelText: some View {
        let t = Text(resolvedText).font(Theme.Typography.label).foregroundStyle(Theme.Palette.ink)
        if state == .thinking && !Theme.Motion.reduce {
            let phase = time.truncatingRemainder(dividingBy: 1.1) / 1.1
            t.overlay(
                LinearGradient(stops: [.init(color: .clear, location: max(0, phase - 0.25)),
                                       .init(color: Theme.Palette.prismCobalt, location: phase),
                                       .init(color: .clear, location: min(1, phase + 0.25))],
                               startPoint: .leading, endPoint: .trailing)
                    .mask(t)
            )
        } else {
            t.contentTransition(.interpolate)
        }
    }
}

/// Countdown ring + summary + Cancel / Now in sleek tonal Liquid Glass (zero divider clutter).
public struct ConfirmPill: View {
    public let summary: String
    public let remaining: Double
    public let total: Double
    public var hovering = false
    public var onApprove: (BuddyModel.ConfirmSource) -> Void
    public var onCancel: () -> Void

    public init(summary: String, remaining: Double, total: Double, hovering: Bool = false,
                onApprove: @escaping (BuddyModel.ConfirmSource) -> Void, onCancel: @escaping () -> Void)
    {
        self.summary = summary
        self.remaining = remaining
        self.total = total
        self.hovering = hovering
        self.onApprove = onApprove
        self.onCancel = onCancel
    }

    public var body: some View {
        let secs = Int(remaining.rounded(.up))
        HStack(spacing: 8) {
            ZStack {
                Circle().stroke(Theme.Palette.ink.opacity(0.10), lineWidth: 2.0)
                Circle().trim(from: 0, to: total > 0 ? remaining / total : 0)
                    .stroke(Theme.Palette.hold, style: StrokeStyle(lineWidth: 2.0, lineCap: .round))
                    .rotationEffect(.degrees(-90))
                Text("\(secs)").font(Theme.Typography.monoStrong).foregroundStyle(Theme.Palette.ink)
            }
            .frame(width: 22, height: 22)
            Text(summary).font(Theme.Typography.label).foregroundStyle(Theme.Palette.ink).lineLimit(1)
            Text("in \(secs) s").font(Theme.Typography.callout.monospacedDigit()).foregroundStyle(Theme.Palette.ink2)
            Button("Cancel", action: onCancel)
                .buttonStyle(PillTextButton(color: Theme.Palette.ink2, filled: false))
                .keyboardShortcut(.cancelAction)
            // No Return shortcut: a Return still on its way from the agent's
            // own typed line must never approve. Esc still cancels.
            Button("Now") { onApprove(Self.buttonSource()) }
                .buttonStyle(PillTextButton(color: Theme.Palette.ink, filled: true))
        }
        .padding(.leading, 7)
        .padding(.trailing, 6)
        .frame(height: 36)
        .modifier(LiquidOverlaySurface(shape: Capsule(), material: .ultraThinMaterial, radius: 18))
        .fixedSize()
        .accessibilityElement(children: .contain)
        .accessibilityLabel("xdive wants to \(summary.lowercased()) in \(secs) seconds")
        .accessibilityAction(named: "Cancel", onCancel)
        .accessibilityAction(named: "Do it now") { onApprove(.accessibility) }
    }

    /// A click, or a key on the focused button (full keyboard access).
    static func buttonSource() -> BuddyModel.ConfirmSource {
        switch (NSApp as NSApplication?)?.currentEvent?.type {
        case .keyDown?, .keyUp?: return .key
        default: return .click
        }
    }
}

struct PillTextButton: ButtonStyle {
    let color: Color
    let filled: Bool
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(Theme.Typography.label)
            .foregroundStyle(color)
            .padding(.horizontal, 10)
            .frame(height: 24)
            .background(Capsule().fill(filled ? Theme.Palette.ink.opacity(configuration.isPressed ? 0.18 : 0.10) : .clear))
            .contentShape(Capsule())
    }
}

/// Legacy speech-tail shape kept for source compatibility; `SpeechBubble` now renders as a clean Liquid Glass Screen Layer card.
public struct BubbleShape: Shape {
    public var tailOnLeft: Bool
    public func path(in r: CGRect) -> Path {
        Path(roundedRect: r, cornerRadius: min(Theme.Radius.card, r.height / 2), style: .continuous)
    }
}

/// Caps proposed width without greedily stretching short text, so single-line
/// bubbles hug naturally while multi-line bubbles wrap cleanly at `maxWidth`.
private struct CappedWidthLayout: Layout {
    let maxWidth: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let sub = subviews.first else { return .zero }
        let capped = ProposedViewSize(
            width: min(proposal.width ?? maxWidth, maxWidth),
            height: proposal.height
        )
        return sub.sizeThatFits(capped)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard let sub = subviews.first else { return }
        sub.place(at: bounds.origin, anchor: .topLeading, proposal: ProposedViewSize(bounds.size))
    }
}

/// Floating Screen Layer speech/transcript card — crisp Trillion X Liquid Glass
/// matching `PopoverView` 1:1 in both dark obsidian (`#141414`) and warm alabaster (`#FFFDF8`).
public struct SpeechBubble: View {
    public static let maxBubbleWidth: CGFloat = 296
    public static let cornerRadius: CGFloat = 16

    public let bubble: BuddyModel.Bubble
    public let time: Double
    public let tailOnLeft: Bool

    public init(bubble: BuddyModel.Bubble, time: Double, tailOnLeft: Bool = true) {
        self.bubble = bubble
        self.time = time
        self.tailOnLeft = tailOnLeft
    }

    public var body: some View {
        let shown = String(bubble.text.prefix(bubble.visible(at: time)))
        let shape = RoundedRectangle(cornerRadius: Self.cornerRadius, style: .continuous)
        let solid = Theme.Accessibility.reduceTransparency || Theme.Accessibility.increaseContrast
            || ProcessInfo.processInfo.environment["XDIVE_SOLID"] == "1"
            || XdiveDataMove.legacyEnv("SOLID") == "1"
        let textColor = bubble.style == .transcript
            ? Theme.Palette.ink2
            : Theme.Palette.ink.opacity(0.92)
        let pulse = Theme.Motion.reduce
            ? 0.85
            : 0.32 + 0.58 * (0.5 + 0.5 * cos(time * 4.2))
        let bubbleOpacity = bubble.opacity(at: time)

        CappedWidthLayout(maxWidth: Self.maxBubbleWidth) {
            bubbleText(shown: shown, color: textColor, pulse: pulse)
                .lineSpacing(4.5)
                .multilineTextAlignment(.leading)
                .allowsTightening(false)
                .lineLimit(4)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
                .background {
                    ZStack(alignment: .top) {
                        shape.fill(solid ? Theme.Palette.surface : Theme.Palette.popoverGlassBacking)
                        LinearGradient(
                            colors: [
                                Color.clear,
                                Theme.Palette.glassRim.opacity(0.65),
                                Color.clear,
                            ],
                            startPoint: .leading,
                            endPoint: .trailing
                        )
                        .frame(height: 1)
                        .padding(.horizontal, 14)
                        .allowsHitTesting(false)
                    }
                    .clipShape(shape)
                }
                .overlay(
                    shape.strokeBorder(
                        Theme.Accessibility.increaseContrast ? Theme.Palette.ink.opacity(0.35) : Theme.Palette.glassBorder,
                        lineWidth: Theme.Accessibility.increaseContrast ? 1 : 0.5
                    )
                )
                .shadow(color: Color.black.opacity(0.16), radius: 18, y: 8)
                .shadow(color: Color.black.opacity(0.08), radius: 3, y: 1)
        }
        .opacity(bubbleOpacity)
        .offset(y: -4 * (1 - bubbleOpacity))
        .accessibilityHidden(true)
    }

    private func bubbleText(shown: String, color: Color, pulse: Double) -> Text {
        let base = Text(shown)
            .font(.system(size: 13.5, weight: .regular))
            .tracking(-0.08)
            .foregroundStyle(color)
        guard bubble.style == .transcript else { return base }
        let sep = shown.isEmpty ? Text("") : Text("\u{00A0}")
        let dot = Text(Image(systemName: "circle.fill"))
            .font(.system(size: 5.5, weight: .regular))
            .baselineOffset(2.0)
            .foregroundStyle(Theme.Palette.canopy.opacity(pulse))
        return base + sep + dot
    }
}

// MARK: - Interactive Floating On-Screen Actor Cursor & Avatar Badges

/// Zero-overhead AppKit click/right-click catcher for floating overlay actor badges.
/// Handles BOTH left-click (`expandMessage: false`) and right-click (`expandMessage: true`)
/// without activating the application or interfering with normal hover tracking.
private struct FloatingActorClickCatcher: NSViewRepresentable {
    let onInteract: (Bool) -> Void

    final class ClickView: NSView {
        var onInteract: ((Bool) -> Void)?

        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

        override func mouseDown(with event: NSEvent) {
            if OverlayPanel.dropsInjected(event.type, event.cgEvent) { return }
            let isControlClick = event.modifierFlags.contains(.control)
            onInteract?(isControlClick)
        }

        override func rightMouseDown(with event: NSEvent) {
            if OverlayPanel.dropsInjected(event.type, event.cgEvent) { return }
            onInteract?(true)
        }
    }

    func makeNSView(context: Context) -> ClickView {
        let v = ClickView(frame: .zero)
        v.onInteract = onInteract
        return v
    }

    func updateNSView(_ nsView: ClickView, context: Context) {
        nsView.onInteract = onInteract
    }
}

/// Interactive floating on-screen actor cursor / avatar badge.
/// Left-click opens the unified `ActorQuickActionCard` (`Open in ⌄`, `Message`, `On the call` / `Invite` / `Kick`);
/// right-click opens it with the quick inline `Message` composer already expanded and ready to type.
/// Uses the exact shared `TactileButtonFace` (pure `#FFFFFF` light mode, obsidian dark mode, zero yellow/beige).
public struct FloatingActorCursorBadge: View {
    public let actor: ActorSeen
    public var connectedNames: Set<String>
    public var speechLevel: Double
    public var selected: Bool
    public var showCursorArrow: Bool
    public var onInteract: (Bool) -> Void

    @ViewState private var hovered: Bool = false
    @Environment(\.livingAvatarStatic) private var avatarStatic

    public init(
        actor: ActorSeen,
        connectedNames: Set<String> = [],
        speechLevel: Double = 0,
        selected: Bool = false,
        showCursorArrow: Bool = false,
        onInteract: @escaping (Bool) -> Void
    ) {
        self.actor = actor
        self.connectedNames = connectedNames
        self.speechLevel = speechLevel
        self.selected = selected
        self.showCursorArrow = showCursorArrow
        self.onInteract = onInteract
    }

    private var shortName: String { ActiveActors.shortName(for: actor.name) }
    private var resolvedProvider: String? { ActiveActors.provider(for: actor) }
    private var isOnCall: Bool { ActiveActors.isOnCall(actor, connectedNames: connectedNames) }
    private var actorStatus: ActorAvatarStatus { ActiveActors.status(for: actor) }

    public var body: some View {
        let badge = HStack(spacing: 6) {
            ActorIdentityStack(
                actorId: shortName,
                size: 22,
                status: actorStatus,
                speechLevel: actor.speaking ? speechLevel : 0,
                provider: resolvedProvider
            )

            Text(shortName)
                .font(.system(size: 11.5, weight: (isOnCall || selected) ? .semibold : .medium))
                .foregroundStyle(Theme.Palette.ink)
                .lineLimit(1)
                .truncationMode(.tail)
                .frame(maxWidth: 116, alignment: .leading)

            Image(systemName: "chevron.down")
                .font(.system(size: 7.5, weight: .semibold))
                .foregroundStyle(hovered || selected ? Theme.Palette.ink : Theme.Palette.ink3)
        }
        .padding(.leading, 5)
        .padding(.trailing, 8)
        .frame(height: 30)
        .buttonFace(primary: false, pressed: selected, cornerRadius: Theme.Radius.button)
        .scaleEffect(hovered && !Theme.Motion.reduce ? 1.02 : 1.0)
        .animation(.easeOut(duration: 0.14), value: hovered)
        .overlay {
            if !avatarStatic {
                FloatingActorClickCatcher(onInteract: onInteract)
            }
        }
        .onHover { hovered = $0 }
        .help("\(shortName) · \(ActiveActors.callStatusLabel(for: actor, connectedNames: connectedNames)) — Click for Open in & actions, right-click to message")
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(shortName), \(ActiveActors.callStatusLabel(for: actor, connectedNames: connectedNames))")
        .accessibilityAction(named: "Open actions") { onInteract(false) }
        .accessibilityAction(named: "Message \(shortName)") { onInteract(true) }

        if showCursorArrow {
            HStack(alignment: .top, spacing: 2) {
                Image(systemName: "cursorarrow")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(Theme.Palette.ink)
                    .shadow(color: Color.black.opacity(0.22), radius: 2, y: 1)
                    .offset(y: -2)
                    .accessibilityHidden(true)
                badge
            }
            .fixedSize()
        } else {
            badge.fixedSize()
        }
    }
}

/// Horizontal cluster of live clickable floating actor cursor/avatar pills shown on the screen overlay.
public struct FloatingActorStrip: View {
    public let actors: [ActorSeen]
    public var connectedNames: Set<String>
    public var speechLevel: Double
    public var selectedActorID: String?
    public var onInteract: (ActorSeen, Bool) -> Void
    public var badgeFrameAnchor: ((ActorSeen, CGRect) -> Void)?

    public init(
        actors: [ActorSeen],
        connectedNames: Set<String> = [],
        speechLevel: Double = 0,
        selectedActorID: String? = nil,
        onInteract: @escaping (ActorSeen, Bool) -> Void,
        badgeFrameAnchor: ((ActorSeen, CGRect) -> Void)? = nil
    ) {
        self.actors = actors
        self.connectedNames = connectedNames
        self.speechLevel = speechLevel
        self.selectedActorID = selectedActorID
        self.onInteract = onInteract
        self.badgeFrameAnchor = badgeFrameAnchor
    }

    public var body: some View {
        HStack(spacing: 6) {
            ForEach(actors) { actor in
                FloatingActorCursorBadge(
                    actor: actor,
                    connectedNames: connectedNames,
                    speechLevel: speechLevel,
                    selected: selectedActorID == actor.id,
                    showCursorArrow: false
                ) { expandMessage in
                    onInteract(actor, expandMessage)
                }
                .background(GeometryReader { g in
                    Color.clear.preference(
                        key: ActorBadgeFramesKey.self,
                        value: [actor.id: g.frame(in: .named("overlay"))]
                    )
                })
            }
        }
        .fixedSize()
    }
}

/// PreferenceKey reporting each floating actor badge's rect in the `"overlay"` coordinate space.
struct ActorBadgeFramesKey: PreferenceKey {
    static var defaultValue: [String: CGRect] = [:]
    static func reduce(value: inout [String: CGRect], nextValue: () -> [String: CGRect]) {
        for (k, v) in nextValue() where !v.isNull && !v.isEmpty {
            value[k] = v
        }
    }
}
