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
        let bands = state == .listening && !micBands.isEmpty ? micBands.map(LivingSignalMath.clamp01) : BuddyModel.fallbackBands(for: level)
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
    public var width: CGFloat

    public init(meter: AudioSignalMeter, width: CGFloat = 84) {
        self.meter = meter
        self.width = width
    }

    public var body: some View {
        VoiceWaveView(level: meter.level, bands: meter.bands)
            .frame(width: width, height: 22)
    }
}

/// Floating Liquid Glass status capsule under the companion:
private struct PillFace: View {
    let id: String?

    var body: some View {
        if let id {
            LivingActorAvatar(actorId: id, size: 20)
        } else {
            XdiveSign(size: 20)
        }
    }
}

/// The one piece that says who hears the person, in its two places: on the sole listener's cursor card,
/// or at the pill's place when no such cursor can be seen.
struct HearingBar: View {
    static let width: CGFloat = 352
    static let cursorWidth: CGFloat = 376
    let hears: BuddyModel.Hears
    let meter: AudioSignalMeter
    var spoken: BuddyModel.Speech? = nil, onCursor = false
    let onStop: () -> Void, onTalk: () -> Void
    var onActionFrame: ((CGRect) -> Void)? = nil

    static func color(for reach: BuddyModel.Hears.Reach) -> Color {
        reach == .open ? Theme.Palette.ink : reach == .busy ? Theme.Palette.hold : reach == .noAnswer ? Theme.Palette.cutaway : Theme.Palette.ink2
    }

    var body: some View {
        let status = Text(verbatim: onCursor ? hears.onCursor : hears.words)
            .font(onCursor ? .system(size: 12, weight: .semibold) : Theme.Typography.headline)
            .foregroundStyle(Self.color(for: hears.reach)).lineLimit(1)
            .fixedSize(horizontal: onCursor, vertical: false)
            .contentTransition(Theme.Motion.reduce ? .opacity : .interpolate)
        let row = HStack(spacing: onCursor ? 6 : 8) {
            if !onCursor, hears.isOpen { FloatingListeningWaveView(meter: meter); Spacer(minLength: 0) }
            status
            if onCursor, hears.isOpen { FloatingListeningWaveView(meter: meter, width: 48) }
            if !onCursor { faces }
            action
        }
        if onCursor {
            row
        } else {
            let shape = RoundedRectangle(cornerRadius: 18, style: .continuous)
            VStack(spacing: 0) {
                if let spoken { Self.speech(spoken, inset: 10).transition(.opacity.animation(Theme.Motion.snappy)) }
                row.padding(.horizontal, 6).frame(height: 36)
            }
            .frame(width: hears.isOpen ? Self.width : nil)
            .modifier(LiquidOverlaySurface(shape: shape, material: .ultraThinMaterial, radius: 18))
            .contentShape(shape).fixedSize()
            .accessibilityElement(children: .combine).accessibilityLabel(spoken?.label ?? hears.words)
        }
    }

    @ViewBuilder private var faces: some View {
        if !hears.isOpen { Image(systemName: "mic.slash.fill").font(.system(size: 13, weight: .semibold)).foregroundStyle(Theme.Palette.ink).frame(width: 24, height: 24).accessibilityHidden(true) }
        else if hears.who.isEmpty { PillFace(id: nil).frame(width: 24, height: 24) }
        else { HStack(spacing: -7) { ForEach(hears.who.prefix(3), id: \.self) { LivingActorAvatar(actorId: $0, size: 24) } } }
    }

    @ViewBuilder private var action: some View {
        Group {
            if hears.isOpen {
                Button("Stop", action: onStop)
                    .buttonStyle(PillTextButton(color: Theme.Palette.ink, filled: true))
                    .fixedSize()
                    .accessibilityLabel("Stop listening")
            } else {
                Button("Talk", action: onTalk)
                    .buttonStyle(PillTextButton(color: Theme.Palette.ink, filled: true))
                    .fixedSize()
            }
        }
        .onGeometryChange(for: CGRect.self) { g in onCursor ? g.frame(in: .named("cursorCard")) : .zero } action: { if !$0.isEmpty { onActionFrame?($0) } }
    }

    @ViewBuilder static func speech(_ line: BuddyModel.Speech, inset: CGFloat = 0) -> some View {
        HStack(alignment: .top, spacing: 8) {
            if let id = line.face { LivingActorAvatar(actorId: id, size: 24) }
            else { Image(systemName: "person.fill").font(Theme.Typography.title).foregroundStyle(Theme.Palette.ink2).frame(width: 24, height: 24) }
            VStack(alignment: .leading, spacing: 3) {
                Text(verbatim: line.name).font(Theme.Typography.headline).lineLimit(1)
                if !line.words.isEmpty { Text(verbatim: line.words).font(Theme.Typography.body).foregroundStyle(line.notice == nil ? Theme.Palette.ink : Theme.Palette.ink2).lineLimit(2).truncationMode(.tail).accessibilityHidden(true) }
                if let missed = line.missed { Text(verbatim: missed).font(Theme.Typography.callout).foregroundStyle(Theme.Palette.cutaway).lineLimit(2) }
            }
            .foregroundStyle(Theme.Palette.ink).frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, inset).padding(.top, inset > 0 ? 10 : 4).accessibilityHidden(true)
    }
}

/// Compact companion status capsule when the companion itself is listening, paused, thinking, working, done or errored.
public struct LabelPill: View {
    public static let pausedResumeSymbol = "waveform"
    public let state: BuddyState, text: String
    public var time: Double = 0, micLevel: Double = 0, micBands: [Double] = [], audioMeter: AudioSignalMeter? = nil
    public var actor: ActorSeen?, speakerName: String? = nil, speakerVerified: Bool = false
    public var onStop: () -> Void, onResume: (() -> Void)?

    public init(state: BuddyState, text: String, time: Double = 0, micLevel: Double = 0, micBands: [Double] = [],
                audioMeter: AudioSignalMeter? = nil, actor: ActorSeen? = nil, speakerName: String? = nil,
                speakerVerified: Bool = false, onStop: @escaping () -> Void, onResume: (() -> Void)? = nil) {
        (self.state, self.text, self.time, self.micLevel, self.micBands) = (state, text, time, micLevel, micBands)
        (self.audioMeter, self.actor, self.speakerName, self.speakerVerified, self.onStop, self.onResume) = (audioMeter, actor, speakerName, speakerVerified, onStop, onResume)
    }

    var resolvedText: String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines), line = trimmed.isEmpty ? state.word : trimmed
        guard let actor else { return line }
        let words = line.dropFirst().first?.isLowercase == true ? line.prefix(1).lowercased() + line.dropFirst() : line
        return "\(ActiveActors.shortName(for: actor.name)): \(words)"
    }

    public var body: some View {
        let radius: CGFloat = state == .listening ? 15 : 14, shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        let bands = micBands.isEmpty ? BuddyModel.fallbackBands(for: LivingSignalMath.clamp01(micLevel)) : micBands.map(LivingSignalMath.clamp01)
        HStack(spacing: 8) {
            PillFace(id: actor?.id)
            if state == .listening {
                if speakerVerified {
                    Image(systemName: "checkmark.seal.fill").foregroundStyle(Theme.Palette.landed)
                        .accessibilityLabel(speakerName.map { "Verified voice: \($0)" } ?? "Verified voice")
                }
                if let audioMeter { FloatingListeningWaveView(meter: audioMeter) }
                else { CenterWaveView(signal: bands, accent: Theme.Palette.canopy, active: true, compact: true, time: time, reduceMotion: Theme.Motion.reduce).frame(width: 84, height: 22) }
            } else { labelText }
            if state == .paused {
                Button(action: { (onResume ?? onStop)() }) {
                    Image(systemName: Self.pausedResumeSymbol).font(.system(size: 10, weight: .semibold)).foregroundStyle(Theme.Palette.canopy).frame(width: 20, height: 20).contentShape(Rectangle())
                }.buttonStyle(.plain).accessibilityLabel("Resume talking")
            } else if state != .done && state != .error {
                Button("Stop", action: onStop)
                    .buttonStyle(PillTextButton(color: Theme.Palette.ink, filled: true))
                    .fixedSize()
                    .accessibilityLabel("Stop task")
            }
        }
        .padding(.leading, 10).padding(.trailing, state == .done || state == .error ? 10 : 5)
        .frame(height: state == .listening ? 30 : 28)
        .modifier(LiquidOverlaySurface(shape: shape, material: .ultraThinMaterial, radius: radius))
        .contentShape(shape).fixedSize()
        .accessibilityElement(children: .combine).accessibilityLabel(actor == nil ? "xdive, \(resolvedText)" : resolvedText)
    }

    @ViewBuilder var labelText: some View {
        let t = Text(verbatim: resolvedText).font(Theme.Typography.label).foregroundStyle(Theme.Palette.ink).lineLimit(1).frame(maxWidth: 350)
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

/// What would happen, word for word. Whoever says yes could read all of it: more than eight lines scroll.
public struct WordForWord: View {
    let words: String
    let action: String
    public init(_ words: String, action: String = "") {
        self.words = words
        self.action = action
    }

    /// Only a button press can carry fields read from its window. A shell line may also contain a colon.
    var fields: [(String, String)]? {
        guard action.hasPrefix("Press \"") || action.hasPrefix("Double-click \"") else { return nil }
        let lines = words.components(separatedBy: "\n")
        let fields = lines.compactMap { line -> (String, String)? in
            guard let split = line.range(of: ": "), !line[..<split.lowerBound].isEmpty else { return nil }
            return (String(line[..<split.upperBound]), String(line[split.upperBound...]))
        }
        return fields.count == lines.count ? fields : nil
    }

    /// How many there are, with 60 letters on each.
    static func lines(_ words: String) -> Int {
        words.split(separator: "\n", omittingEmptySubsequences: false).reduce(0) { $0 + max(1, ($1.count + 59) / 60) }
    }

    public var body: some View {
        let all = Text(verbatim: words).font(.system(size: 11, design: .monospaced)).foregroundStyle(Theme.Palette.ink2)
        if let fields {
            VStack(alignment: .leading, spacing: 2) {
                ForEach(fields.indices, id: \.self) { i in
                    (Text(verbatim: fields[i].0).foregroundColor(Theme.Palette.ink2)
                     + Text(verbatim: fields[i].1).foregroundColor(Theme.Palette.ink))
                        .font(Theme.Typography.callout)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        } else if Self.lines(words) > 8 {
            // Eight and a half of them are to be seen: the half one says that it goes on.
            ScrollView { all }.frame(height: 119)
        } else {
            all.fixedSize(horizontal: false, vertical: true)
        }
    }
}

/// What an AI wants to do, Cancel with the time that is left, and Allow. Only the person answers it.
public struct ConfirmPill: View {
    public let summary: String
    let faceID: String?
    let action: String
    /// What would happen, word for word. Whoever says yes to a command has read it.
    public var exactly: String?
    public let remaining: Double
    public var onApprove: (BuddyModel.ConfirmSource) -> Void
    public var onCancel: () -> Void

    public init(_ question: BuddyModel.Confirm, remaining: Double,
                onApprove: @escaping (BuddyModel.ConfirmSource) -> Void, onCancel: @escaping () -> Void) {
        self.init(summary: question.words, exactly: question.exactly, remaining: remaining,
                  who: question.who, action: question.summary, onApprove: onApprove, onCancel: onCancel)
    }

    public init(summary: String, exactly: String? = nil, remaining: Double, who: String? = nil, action: String = "",
                onApprove: @escaping (BuddyModel.ConfirmSource) -> Void, onCancel: @escaping () -> Void)
    {
        let name = who?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        faceID = name.isEmpty || name.lowercased() == "xdive" ? nil : BuddyModel.Confirm.name(name)
        self.action = action
        self.summary = summary
        self.exactly = exactly
        self.remaining = remaining
        self.onApprove = onApprove
        self.onCancel = onCancel
    }

    public var body: some View {
        let secs = Int(remaining.rounded(.up))
        HStack(spacing: 8) {
            PillFace(id: faceID)
            CappedWidthLayout(maxWidth: 420) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(verbatim: summary).font(Theme.Typography.label).foregroundStyle(Theme.Palette.ink).fixedSize(horizontal: false, vertical: true)
                    if let exactly { WordForWord(exactly, action: action) }
                    Text(BuddyModel.Confirm.noAnswer).font(Theme.Typography.callout).foregroundStyle(Theme.Palette.ink2)
                }
            }
            Text(BuddyModel.Confirm.seconds(secs)).font(Theme.Typography.monoStrong).foregroundStyle(Theme.Palette.ink)
            Button("Cancel", action: onCancel)
            .buttonStyle(PillTextButton(color: Theme.Palette.ink2, filled: false))
            .keyboardShortcut(.cancelAction)
            // No Return shortcut: a Return still on its way from the agent's
            // own typed line must never approve. Esc still cancels.
            Button("Allow") { onApprove(Self.buttonSource()) }
                .buttonStyle(PillTextButton(color: Theme.Palette.ink, filled: true))
        }
        .padding(.leading, 14)
        .padding(.trailing, 6)
        .padding(.vertical, 6)
        .modifier(LiquidOverlaySurface(shape: RoundedRectangle(cornerRadius: 18, style: .continuous), material: .ultraThinMaterial, radius: 18))
        .fixedSize()
        .accessibilityElement(children: .contain)
        .accessibilityLabel(BuddyModel.confirmWords([summary, exactly].compactMap { $0 }.joined(separator: " "), seconds: secs))
        .accessibilityAction(named: "Cancel", onCancel)
        .accessibilityAction(named: "Allow") { onApprove(.accessibility) }
    }

    /// A click, or a key on the focused button (full keyboard access).
    static func buttonSource() -> BuddyModel.ConfirmSource {
        switch (NSApp as NSApplication?)?.currentEvent?.type {
        case .keyDown?, .keyUp?: return .key
        default: return .click
        }
    }
}

struct NoticePill: View {
    let notice: PersonNotice
    var maxWidth: CGFloat = 520
    @ViewState var isOpen = false
    let answer: (Bool) -> Void

    var body: some View {
        HStack(spacing: Theme.Space.s8) {
            XdiveSign(size: 20)
            CappedWidthLayout(maxWidth: maxWidth) {
                NoticeText(text: notice.text, details: notice.details, problem: notice.problem, isOpen: $isOpen)
            }
            NoticeButtons(notice: notice, answer: answer)
        }
        .padding(.leading, 14)
        .padding(.trailing, 6)
        .padding(.vertical, 6)
        .frame(minHeight: 36)
        .modifier(LiquidOverlaySurface(shape: RoundedRectangle(cornerRadius: 18, style: .continuous), material: .ultraThinMaterial, radius: 18))
        .fixedSize()
        .accessibilityElement(children: .contain)
    }
}

/// The same notice when it stands on the cursor card of whoever caused it.
struct CursorNotice: View {
    let notice: PersonNotice
    let actorName: String
    @Binding var isOpen: Bool
    let answer: (Bool) -> Void
    var onFrames: ((LiveCursor.NoticeFrames) -> Void)? = nil

    @ViewState private var frames = LiveCursor.NoticeFrames()

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            NoticeText(
                text: notice.textOnCard(for: actorName),
                details: notice.details,
                problem: notice.problem,
                isOpen: $isOpen,
                onDetailsFrame: { update(\.details, $0) }
            )
            NoticeButtons(
                notice: notice,
                answer: answer,
                onCloseFrame: { update(\.close, $0) },
                onButtonFrame: { update(\.button, $0) }
            )
        }
        .padding(.top, 4)
        .onChange(of: notice.identity) { _, _ in
            frames = .init()
            onFrames?(frames)
        }
    }

    private func update(_ path: WritableKeyPath<LiveCursor.NoticeFrames, CGRect>, _ rect: CGRect) {
        guard frames[keyPath: path] != rect else { return }
        frames[keyPath: path] = rect
        onFrames?(frames)
    }
}

/// The same notice when it waits quietly in the bell list or Voice settings.
public struct QuietNoticeRow: View {
    let notice: PersonNotice
    @ViewState private var isOpen: Bool
    let answer: (Bool) -> Void

    public init(notice: PersonNotice, isOpen: Bool = false, answer: @escaping (Bool) -> Void) {
        self.notice = notice
        _isOpen = ViewState(initialValue: isOpen)
        self.answer = answer
    }

    public var body: some View {
        HStack(alignment: .top, spacing: Theme.Space.s8) {
            XdiveSign(size: 20)
                .padding(.top, 1)
            VStack(alignment: .leading, spacing: Theme.Space.s8) {
                NoticeText(text: notice.text, details: notice.details, problem: notice.problem, isOpen: $isOpen)
                NoticeButtons(notice: notice, answer: answer)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous).fill(Theme.Palette.glassWell))
        .accessibilityElement(children: .contain)
    }
}

private struct NoticeText: View {
    let text: String
    let details: [String]
    let problem: String?
    @Binding var isOpen: Bool
    var onDetailsFrame: ((CGRect) -> Void)? = nil

    var body: some View {
        let tracksDetails = onDetailsFrame != nil
        VStack(alignment: .leading, spacing: 2) {
            if details.isEmpty {
                line
            } else {
                Button { isOpen.toggle() } label: {
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        line
                        Image(systemName: isOpen ? "chevron.up" : "chevron.down")
                            .font(Theme.Typography.callout)
                            .foregroundStyle(Theme.Palette.ink2)
                            .accessibilityHidden(true)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityHint(isOpen ? "Hides what changed" : "Shows what changed")
                .onGeometryChange(for: CGRect.self) { g in tracksDetails ? g.frame(in: .named("cursorCard")) : .zero } action: {
                    if !$0.isEmpty { onDetailsFrame?($0) }
                }
                if isOpen {
                    ForEach(details, id: \.self) { detail in
                        Text(verbatim: detail)
                            .font(Theme.Typography.callout)
                            .foregroundStyle(Theme.Palette.ink2)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .transition(.opacity)
                }
            }
            if let problem {
                Text(verbatim: problem)
                    .font(Theme.Typography.callout)
                    .foregroundStyle(Theme.Palette.cutaway)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var line: some View {
        Text(verbatim: text)
            .font(Theme.Typography.label)
            .foregroundStyle(Theme.Palette.ink)
            .multilineTextAlignment(.leading)
            .fixedSize(horizontal: false, vertical: true)
    }
}

private struct NoticeButtons: View {
    let notice: PersonNotice
    let answer: (Bool) -> Void
    var onCloseFrame: ((CGRect) -> Void)? = nil
    var onButtonFrame: ((CGRect) -> Void)? = nil

    var body: some View {
        let tracksClose = onCloseFrame != nil
        let tracksButton = onButtonFrame != nil
        HStack(spacing: Theme.Space.s8) {
            Button(notice.close) { answer(false) }
                .buttonStyle(PillTextButton(color: Theme.Palette.ink2, filled: false))
                .fixedSize()
                .disabled(notice.busy)
                .onGeometryChange(for: CGRect.self) { g in tracksClose ? g.frame(in: .named("cursorCard")) : .zero } action: {
                    if !$0.isEmpty { onCloseFrame?($0) }
                }
            Button(notice.button) { answer(true) }
                .buttonStyle(PillTextButton(color: Theme.Palette.ink, filled: true))
                .fixedSize()
                .disabled(notice.busy)
                .onGeometryChange(for: CGRect.self) { g in tracksButton ? g.frame(in: .named("cursorCard")) : .zero } action: {
                    if !$0.isEmpty { onButtonFrame?($0) }
                }
        }
    }
}

/// xDive's sign: three cursors, each in its own color (`mac-look-app/xdive-sign.png`).
public struct XdiveSign: View {
    private static let picture = Bundle.xdiveClient.file("xdive-sign.png", in: "mac-look-app").flatMap(NSImage.init(contentsOf:))
    let size: CGFloat
    public init(size: CGFloat) { self.size = size }

    public var body: some View {
        Image(nsImage: Self.picture ?? NSImage()).resizable().interpolation(.high).scaledToFit().frame(width: size, height: size)
            .accessibilityHidden(true)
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
