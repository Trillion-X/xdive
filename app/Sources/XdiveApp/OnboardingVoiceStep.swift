import AppKit
import XdiveClient
import XdiveCore
import SwiftUI

/// Step 4, Voice: calm interactive voice + hotkey trial stage.
/// Centered tactile 3D physical keycaps (`⌃` `⌥`) built on `TactileButtonFace`,
/// a live try-it transcript preview box with our silky aurora wave underneath,
/// a lifted-vs-flat 2-way speech choice (`On this Mac` vs `Cloud`),
/// and a lifted-vs-flat 2-way reply choice (`Speak replies` vs `Text only`).
/// Nothing downloads until the user picks `On this Mac`, and nothing is bundled in the DMG.
extension OnboardingView {
    private var defaultSpeechModel: LocalSpeechModel {
        LocalSpeechModel.named(LocalSpeechModel.defaultID) ?? LocalSpeechModel.all[0]
    }

    private var activeLocalDownload: (model: LocalSpeechModel, progress: Double)? {
        for m in LocalSpeechModel.all {
            if case .downloading(let p) = speech.state(m.id) { return (m, p) }
        }
        return nil
    }

    private var localSpeechSelected: Bool {
        !state.speechModel.isEmpty || activeLocalDownload != nil
    }

    @ViewBuilder var voiceStep: some View {
        VStack(alignment: .leading, spacing: 18) {
            VoiceTrialStageView(state: state, overlayModel: state.overlay.model)
            voiceModeChoice
            voiceReplyChoice
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .onAppear { if !isStatic { speech.refresh() } }
    }

    /// Clean lifted-vs-flat 2-way speech choice (`On this Mac` vs `Cloud`).
    /// Matches `LiveListeningOptionCard`: selected = lifted `TactileButtonFace(primary: false)`,
    /// unselected = quiet flat recessed well, zero badges, zero green borders.
    @ViewBuilder private var voiceModeChoice: some View {
        let model = defaultSpeechModel
        let modelState = speech.state(model.id)
        let macSelected = localSpeechSelected
        let unavailable = !speech.available || speech.needsRuntime
        let macSubtitle: String = {
            if case .failed(let why) = modelState { return why }
            if unavailable { return "Unavailable in this build." }
            return "Keeps your voice private on this computer."
        }()

        VStack(alignment: .leading, spacing: Theme.Space.s8) {
            Text("Speech to text")
                .font(T.caption)
                .foregroundStyle(P.ink3)
                .padding(.horizontal, Theme.Space.s4)
                .obLabel("Speech to text")

            HStack(alignment: .top, spacing: 10) {
                OnboardingTactilePickerCard(
                    symbol: "laptopcomputer",
                    title: "On this computer",
                    subtitle: macSubtitle,
                    selected: macSelected,
                    disabled: unavailable || activeLocalDownload != nil,
                    progress: activeLocalDownload?.progress,
                    accessibilityLabelText: "On this computer",
                    accessibilityHintText: "Keeps your voice private on this computer using \(model.name)."
                ) {
                    selectOnThisMac()
                }

                OnboardingTactilePickerCard(
                    symbol: "cloud",
                    title: "Cloud",
                    subtitle: "Works instantly with no download.",
                    selected: !macSelected,
                    accessibilityLabelText: "Cloud",
                    accessibilityHintText: "Works instantly with no download. Sends your voice to the companies you agreed to."
                ) {
                    if activeLocalDownload != nil { speech.cancel() }
                    state.speechModel = ""
                }
            }
            .fixedSize(horizontal: false, vertical: true)
            .animation(Theme.Motion.snappy, value: macSelected)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func selectOnThisMac() {
        let model = defaultSpeechModel
        if speech.state(model.id) == .ready {
            state.speechModel = model.id
            return
        }
        if let readyFallback = LocalSpeechModel.all.first(where: { speech.state($0.id) == .ready }) {
            state.speechModel = readyFallback.id
            return
        }
        download(model)
    }

    func download(_ m: LocalSpeechModel) {
        speech.install(m.id) { [state] in state.speechModel = m.id }
    }

    var speechNote: String {
        state.speechModel.isEmpty
            ? "Nothing downloads until you pick On this computer. You can switch later in Settings > Voice."
            : "Your voice stays on this computer, so Live mode stays off. The text of what you say still goes to your model."
    }

    /// Clean lifted-vs-flat 2-way reply style choice (`Speak replies` vs `Text only`).
    /// Zero toggle switch, zero `"Off"` text, matching `LiveListeningOptionCard`.
    @ViewBuilder private var voiceReplyChoice: some View {
        VStack(alignment: .leading, spacing: Theme.Space.s8) {
            Text("Replies")
                .font(T.caption)
                .foregroundStyle(P.ink3)
                .padding(.horizontal, Theme.Space.s4)
                .obLabel("Replies")

            HStack(alignment: .top, spacing: 10) {
                OnboardingTactilePickerCard(
                    symbol: "speaker.wave.2",
                    title: "Speak replies",
                    subtitle: "Reads answers out loud and on screen.",
                    selected: state.voiceOn,
                    accessibilityLabelText: "Speak replies",
                    accessibilityHintText: "Reads answers out loud and on screen."
                ) {
                    state.voiceOn = true
                }

                OnboardingTactilePickerCard(
                    symbol: "text.bubble",
                    title: "Text only",
                    subtitle: "Shows answers quietly on screen.",
                    selected: !state.voiceOn,
                    accessibilityLabelText: "Text only",
                    accessibilityHintText: "Shows answers quietly on screen."
                ) {
                    state.voiceOn = false
                }
            }
            .fixedSize(horizontal: false, vertical: true)
            .animation(Theme.Motion.snappy, value: state.voiceOn)

            if state.voiceOn {
                HStack(spacing: 12) {
                    OBSegments(
                        label: "Reply voice",
                        options: [(SpeechSettings.Engine.voiceServer, "On this computer"), (.openai, "OpenAI")],
                        selection: Binding(get: { state.voiceEngine }, set: { e in
                            state.voiceEngine = e
                            state.voiceName = ""
                        })
                    )
                    Spacer(minLength: 8)
                    Button { state.playTestReply() } label: {
                        Label("Play a test reply", systemImage: "speaker.wave.2.fill").labelStyle(.titleAndIcon)
                    }
                    .buttonStyle(OBSecondaryButton())
                    .obControl("Play a test reply", hint: "Speaks one sample line in the chosen voice. No microphone needed.")
                }
                .padding(.top, 2)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

// MARK: - Shared Lifted-vs-Flat Tactile Picker Card (Matches LiveListeningOptionCard)

/// Side-by-side lifted-vs-flat picker card matching `LiveListeningOptionCard`:
/// - Selected = lifted `TactileButtonFace(primary: false)` (identical 3D bevel, rim & contact shadow)
/// - Unselected = quiet flat recessed well (`P.glassWell.opacity(0.58)`), zero borders, zero badges
/// - Transparent centered monochrome SF Symbol + title + 1 short honest line
struct OnboardingTactilePickerCard: View {
    let symbol: String
    let title: String
    let subtitle: String
    let selected: Bool
    var disabled: Bool = false
    var progress: Double? = nil
    let accessibilityLabelText: String
    let accessibilityHintText: String
    let action: () -> Void

    @State private var hovered = false

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous)
        Button(action: action) {
            VStack(alignment: .center, spacing: 8) {
                Image(systemName: symbol)
                    .font(.system(size: 18, weight: .medium))
                    .foregroundStyle(selected ? P.ink : P.ink2)
                    .frame(height: 22)
                    .accessibilityHidden(true)

                VStack(alignment: .center, spacing: 3) {
                    Text(title)
                        .font(.system(size: 13.5, weight: selected ? .semibold : .medium))
                        .foregroundStyle(selected ? P.ink : P.ink2)
                        .lineLimit(1)

                    if let progress {
                        HStack(spacing: 8) {
                            OBProgressBar(value: progress)
                            Text("\(Int(progress * 100))%")
                                .font(.system(size: 11.5, weight: .medium).monospacedDigit())
                                .foregroundStyle(P.ink2)
                        }
                        .padding(.top, 2)
                    } else {
                        Text(subtitle)
                            .font(T.callout)
                            .foregroundStyle(selected ? P.ink2 : P.ink3)
                            .multilineTextAlignment(.center)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 14)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .background {
                if selected {
                    TactileButtonFace(primary: false, pressed: false, cornerRadius: Theme.Radius.card)
                } else {
                    shape.fill(hovered ? P.glassWell : P.glassWell.opacity(0.58))
                }
            }
            .contentShape(shape)
            .opacity(disabled ? 0.55 : 1)
        }
        .buttonStyle(TactilePressStyle())
        .disabled(disabled)
        .onHover { hovered = $0 }
        .accessibilityElement(children: .ignore)
        .obControl(
            accessibilityLabelText,
            hint: accessibilityHintText,
            value: selected ? "Selected" : "Not selected"
        )
        .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
    }
}

// MARK: - Interactive Voice + Hotkey Trial Stage

/// Pure keycap descriptor for the interactive hotkey trial stage (`⌃ control` `⌥ option`, or any custom talk shortcut).
struct VoiceTrialKeycapSpec: Equatable, Identifiable, Sendable {
    let id: String
    let symbol: String?
    let label: String
    let modifier: Shortcut.Modifier?
    let keyCode: UInt16?

    var isSpacebar: Bool { keyCode == 49 }

    static func specs(for shortcut: Shortcut) -> [VoiceTrialKeycapSpec] {
        var result: [VoiceTrialKeycapSpec] = shortcut.modifiers.sorted().map { mod in
            let name: String
            switch mod {
            case .control: name = "control"
            case .option: name = "option"
            case .shift: name = "shift"
            case .cmd: name = "command"
            }
            return VoiceTrialKeycapSpec(
                id: "mod-\(mod.rawValue)",
                symbol: mod.symbol,
                label: name,
                modifier: mod,
                keyCode: nil
            )
        }
        if !shortcut.isModifierOnly {
            let name = shortcut.keyCode == 49 ? "space" : Shortcut.keyName(shortcut.keyCode)
            result.append(VoiceTrialKeycapSpec(
                id: "key-\(shortcut.keyCode)",
                symbol: nil,
                label: name,
                modifier: nil,
                keyCode: shortcut.keyCode
            ))
        }
        return result
    }

    func isPressed(
        activeModifiers: Set<Shortcut.Modifier>,
        activeKeyCodes: Set<UInt16>,
        chordActive: Bool
    ) -> Bool {
        if chordActive { return true }
        if let modifier { return activeModifiers.contains(modifier) }
        if let keyCode { return activeKeyCodes.contains(keyCode) }
        return false
    }

    static func isChordHeld(
        shortcut: Shortcut,
        activeModifiers: Set<Shortcut.Modifier>,
        activeKeyCodes: Set<UInt16>
    ) -> Bool {
        guard !shortcut.modifiers.isEmpty || !shortcut.isModifierOnly else { return false }
        let modifiersMatch = shortcut.modifiers.isSubset(of: activeModifiers)
        if shortcut.isModifierOnly {
            return modifiersMatch && activeModifiers == shortcut.modifiers
        }
        return modifiersMatch && activeKeyCodes.contains(shortcut.keyCode)
    }
}

/// Pure display state for the live try-it transcript preview box.
enum VoiceTrialDisplayState: Equatable, Sendable {
    case idle(placeholder: String)
    case listening
    case transcript(text: String, live: Bool)

    var isActive: Bool {
        switch self {
        case .idle: return false
        case .listening: return true
        case .transcript(_, let live): return live
        }
    }

    var text: String {
        switch self {
        case .idle(let placeholder): return placeholder
        case .listening: return "Listening…"
        case .transcript(let text, _): return text
        }
    }

    var accessibilityDescription: String {
        switch self {
        case .idle(let placeholder): return "Live voice trial. \(placeholder)"
        case .listening: return "Live voice trial. Listening."
        case .transcript(let text, let live):
            return live ? "Live voice trial. Hearing: \(text)" : "Live voice trial. Heard: \(text)"
        }
    }

    static func placeholder(for shortcut: Shortcut) -> String {
        "Hold \(shortcut.display) and say anything to try it out…"
    }

    static func resolve(
        shortcut: Shortcut,
        isChordHeld: Bool,
        isListening: Bool,
        overlayState: BuddyState,
        micLevel: Double,
        liveBubble: BuddyModel.Bubble?,
        retainedTranscript: String
    ) -> VoiceTrialDisplayState {
        let active = isChordHeld || isListening || overlayState == .listening || micLevel > 0.05
        if let bubble = liveBubble, bubble.style == .transcript {
            let trimmed = bubble.text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                return .transcript(text: trimmed, live: active)
            }
        }
        let retained = retainedTranscript.trimmingCharacters(in: .whitespacesAndNewlines)
        if !retained.isEmpty && !active {
            return .transcript(text: retained, live: false)
        }
        if active {
            return .listening
        }
        return .idle(placeholder: placeholder(for: shortcut))
    }
}

/// Centered single-focus interactive stage:
/// tactile 3D physical keycaps (`⌃` `⌥`) cleanly side-by-side (zero `+` symbol)
/// built identically on `TactileButtonFace`, paired with a live try-it transcript
/// preview box and our silky aurora wave underneath.
struct VoiceTrialStageView: View {
    @ObservedObject var state: AppState
    @ObservedObject var overlayModel: BuddyModel

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.onboardingStatic) private var isStatic

    @ViewState private var activeModifiers: Set<Shortcut.Modifier> = []
    @ViewState private var activeKeyCodes: Set<UInt16> = []
    @ViewState private var retainedTranscript: String = ""
    @ViewState private var eventMonitor: Any?

    private var talkShortcut: Shortcut { state.companion.talk }
    private var keycaps: [VoiceTrialKeycapSpec] { VoiceTrialKeycapSpec.specs(for: talkShortcut) }

    private var isChordHeld: Bool {
        VoiceTrialKeycapSpec.isChordHeld(
            shortcut: talkShortcut,
            activeModifiers: activeModifiers,
            activeKeyCodes: activeKeyCodes
        )
    }

    private var trialState: VoiceTrialDisplayState {
        VoiceTrialDisplayState.resolve(
            shortcut: talkShortcut,
            isChordHeld: isChordHeld,
            isListening: state.listening,
            overlayState: overlayModel.state,
            micLevel: overlayModel.micLevel,
            liveBubble: overlayModel.bubble,
            retainedTranscript: retainedTranscript
        )
    }

    var body: some View {
        let active = trialState.isActive
        let isDark = colorScheme == .dark
        let paused = reduceMotion || isStatic

        VStack(alignment: .center, spacing: 14) {
            // Tactile 3D physical keycaps side-by-side (zero '+' symbol)
            HStack(spacing: 10) {
                ForEach(keycaps) { spec in
                    let keyDown = spec.isPressed(
                        activeModifiers: activeModifiers,
                        activeKeyCodes: activeKeyCodes,
                        chordActive: active
                    )
                    VoiceTrialKeycapView(
                        spec: spec,
                        pressed: keyDown,
                        illuminated: active,
                        reduceMotion: reduceMotion
                    )
                }
            }
            .padding(.top, 2)
            .accessibilityElement(children: .ignore)
            .obLabel("Hold \(talkShortcut.words) to talk, in any app. Change it in Settings > Shortcuts.")

            // Live try-it transcript preview box + silky aurora wave underneath
            VStack(alignment: .leading, spacing: 0) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    if active {
                        Circle()
                            .fill(P.canopy)
                            .frame(width: 7, height: 7)
                            .shadow(color: P.canopy.opacity(0.65), radius: 4, y: 0)
                            .accessibilityHidden(true)
                    }
                    transcriptLabel
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(.horizontal, 18)
                .padding(.top, 14)
                .padding(.bottom, 4)
                .frame(minHeight: 44, alignment: .topLeading)

                TimelineView(.animation(paused: paused)) { ctx in
                    let t = reduceMotion ? 0.0 : (isStatic ? 1.55 : ctx.date.timeIntervalSinceReferenceDate)
                    let rawMic = max(0.0, min(1.0, overlayModel.micLevel))
                    let floorLevel: Double = active
                        ? (reduceMotion ? 0.36 : 0.32 + 0.14 * (0.5 + 0.5 * sin(t * 2.2)))
                        : (reduceMotion ? 0.14 : 0.16 + 0.07 * (0.5 + 0.5 * sin(t * 1.35)))
                    let level = max(rawMic, floorLevel)
                    let bands: [Double] = (0..<12).map { i in
                        let harmonic = 0.62 + 0.38 * sin(t * (1.85 + Double(i) * 0.21) + Double(i) * 0.68)
                        return max(0.0, min(1.0, level * harmonic))
                    }
                    CenterWaveView(
                        signal: bands,
                        colors: LivingSignalPalette.screenLookPrism,
                        active: active,
                        compact: true,
                        time: t,
                        ribbonCount: 12,
                        reduceMotion: reduceMotion
                    )
                    .frame(height: 28)
                }
                .frame(height: 28)
                .padding(.horizontal, 10)
                .padding(.bottom, 6)
                .accessibilityHidden(true)
            }
            .frame(maxWidth: 488)
            .background {
                let shape = RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous)
                let fill: Color = isDark
                    ? Color(white: active ? 0.105 : 0.082)
                    : Color.white
                let stroke: Color = {
                    if active { return P.canopy.opacity(isDark ? 0.58 : 0.52) }
                    return isDark ? Color.white.opacity(0.11) : Color.black.opacity(0.11)
                }()
                ZStack {
                    shape.fill(fill)
                        .shadow(
                            color: active
                                ? P.canopy.opacity(isDark ? 0.20 : 0.10)
                                : Color.black.opacity(isDark ? 0.32 : 0.05),
                            radius: active ? 10 : 4,
                            y: active ? 2 : 2
                        )
                    shape.strokeBorder(stroke, lineWidth: active ? 1.15 : 0.85)
                }
            }
            .animation(reduceMotion ? nil : .easeOut(duration: 0.18), value: active)
            .accessibilityElement(children: .ignore)
            .obLabel(trialState.accessibilityDescription)
        }
        .frame(maxWidth: .infinity)
        .onAppear {
            guard !isStatic else { return }
            installEventMonitor()
        }
        .onDisappear {
            removeEventMonitor()
        }
        .onChange(of: overlayModel.bubble) { _, bubble in
            guard let bubble, bubble.style == .transcript else { return }
            let trimmed = bubble.text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                retainedTranscript = trimmed
            }
        }
        .onChange(of: state.listening) { _, listening in
            if listening {
                retainedTranscript = ""
            }
        }
    }

    @ViewBuilder private var transcriptLabel: some View {
        switch trialState {
        case .idle(let placeholder):
            Text(placeholder)
                .font(.system(size: 14.5, weight: .regular))
                .tracking(-0.1)
                .foregroundStyle(P.ink3)
                .lineLimit(2)
        case .listening:
            Text("Listening…")
                .font(.system(size: 15, weight: .medium))
                .tracking(-0.15)
                .foregroundStyle(P.ink2)
                .lineLimit(1)
        case .transcript(let text, _):
            Text(text)
                .font(.system(size: 15, weight: .medium))
                .tracking(-0.15)
                .foregroundStyle(P.ink)
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func installEventMonitor() {
        guard eventMonitor == nil else { return }
        eventMonitor = NSEvent.addLocalMonitorForEvents(matching: [.flagsChanged, .keyDown, .keyUp]) { event in
            let mods = Shortcut.modifiers(fromFlags: UInt64(event.modifierFlags.rawValue))
            activeModifiers = mods
            if event.type == .keyDown {
                activeKeyCodes.insert(event.keyCode)
            } else if event.type == .keyUp {
                activeKeyCodes.remove(event.keyCode)
            }
            return event
        }
    }

    private func removeEventMonitor() {
        if let monitor = eventMonitor {
            NSEvent.removeMonitor(monitor)
        }
        eventMonitor = nil
        activeModifiers = []
        activeKeyCodes = []
    }
}

/// Tactile 3D physical keycap built strictly on our unified `TactileButtonFace`
/// so `control` and `option` share identical 3D tactile depth, borders, and crisp
/// contrast in both dark mode and light mode.
struct VoiceTrialKeycapView: View {
    let spec: VoiceTrialKeycapSpec
    let pressed: Bool
    let illuminated: Bool
    let reduceMotion: Bool

    @Environment(\.colorScheme) private var colorScheme

    private var capWidth: CGFloat {
        if spec.isSpacebar { return 148 }
        return spec.modifier != nil ? 80 : 64
    }

    private let capHeight: CGFloat = 56
    private let cornerRadius: CGFloat = 10

    var body: some View {
        let isDark = colorScheme == .dark
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        let symbolColor: Color = {
            if illuminated || pressed {
                return isDark ? P.canopyHi : P.canopyDeep
            }
            return P.ink
        }()
        let labelColor: Color = (illuminated || pressed) ? P.ink : P.ink2

        ZStack {
            TactileButtonFace(primary: false, pressed: pressed, cornerRadius: cornerRadius)

            if illuminated {
                shape.fill(P.canopy.opacity(isDark ? 0.14 : 0.06))
                shape.strokeBorder(
                    isDark ? P.canopyHi.opacity(0.82) : P.canopy.opacity(0.72),
                    lineWidth: 1.25
                )
            }

            if let symbol = spec.symbol {
                VStack(alignment: .leading, spacing: 0) {
                    Text(symbol)
                        .font(.system(size: 14.5, weight: .semibold, design: .rounded))
                        .foregroundStyle(symbolColor)
                    Spacer(minLength: 2)
                    Text(spec.label)
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(labelColor)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
            } else {
                Text(spec.label)
                    .font(.system(size: spec.isSpacebar ? 12 : 14, weight: .medium, design: .rounded))
                    .foregroundStyle(labelColor)
            }
        }
        .frame(width: capWidth, height: capHeight)
        .offset(y: pressed ? 1.5 : 0)
        .shadow(
            color: illuminated ? P.canopy.opacity(isDark ? 0.30 : 0.15) : .clear,
            radius: 10,
            y: 2
        )
        .animation(
            reduceMotion ? .easeOut(duration: 0.1) : .spring(response: 0.16, dampingFraction: 0.72),
            value: pressed
        )
        .animation(
            reduceMotion ? .easeOut(duration: 0.12) : .easeOut(duration: 0.18),
            value: illuminated
        )
    }
}

/// A thin progress bar drawn in SwiftUI (so it also renders to PNG).
struct OBProgressBar: View {
    let value: Double
    var body: some View {
        GeometryReader { g in
            ZStack(alignment: .leading) {
                Capsule().fill(P.glassBorder)
                Capsule().fill(P.canopy).frame(width: g.size.width * min(1, max(0, value)))
            }
        }
        .frame(height: 6)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Download progress")
        .accessibilityValue("\(Int(value * 100)) percent")
    }
}
