import AVFoundation
import ScreenLookMacChrome
import SwiftUI
import XdiveClient
import XdiveCore

/// What a word, a gesture, a few keys or a sound can set off. Each has the name of the button or setting that does the same.
struct TriggerAction {
    let name: String
    /// The first is what gets saved. The service takes the others for the same thing.
    let ids: [String]
    /// Required default JSON arguments when this preset is selected (e.g. `call_mic` -> `{"state":"mute"}`).
    let defaultArgs: [String: JSONValue]

    init(_ name: String, _ ids: String..., defaultArgs: [String: JSONValue] = [:]) {
        self.name = name
        self.ids = ids
        self.defaultArgs = defaultArgs
    }

    private static let everybody = TriggerAction("Open everything your AIs show", "show_everyone")
    static var groups: [[TriggerAction]] {
        [
            [TriggerAction("Start or stop Live", "toggle_live", "talk.toggle"),
             TriggerAction("End call", "call_end"),
             TriggerAction("Leave call", "call_leave"),
             TriggerAction("Mute your mic", "call_mic", "pause_mic", defaultArgs: ["state": .string("mute")]),
             TriggerAction("Unmute your mic", "unmute_mic", "resume_mic"),
             TriggerAction("Stop xdive talking", "call_voice_control", "audio.mute_all", defaultArgs: ["action": .string("stop_speaking")]),
             TriggerAction("Stop Moments", "moments_stop"),
             TriggerAction("Stop everything", "control.emergency_stop")],
            [TriggerAction("Press “Allow”", "approve_pending", "decision.approve", "decision.confirm"),
             TriggerAction("Say no to a question", "dismiss_pending", "decision.dismiss")],
            [TriggerAction("Open the box to type in", "coordinator.focus"),
             TriggerAction("Keep xdive on the screen", "undock"),
             TriggerAction("Put xdive back in the menu bar", "dock")] + (AIDesktops.areOn ? [everybody] : []),
            [TriggerAction("Let nobody else in", "party_set_mode:lock"),
             TriggerAction("Ask before joining", "party_set_mode:knock"),
             TriggerAction("Let anybody in", "party_set_mode:open")],
            [TriggerAction("Click where you look", "pointer.click_at_gaze"),
             TriggerAction("Double-click where you look", "pointer.double_click_at_gaze"),
             TriggerAction("Right-click where you look", "pointer.secondary_click_at_gaze"),
             TriggerAction("Show or hide where you look", "gaze_cursor.toggle_visibility")],
        ]
    }

    /// Required default JSON arguments for a preset operation id (empty dictionary for ops without required args).
    static func defaultArgs(for op: String) -> [String: JSONValue] {
        let lower = op.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if lower == "call_mic" { return ["state": .string("mute")] }
        if lower == "call_voice_control" { return ["action": .string("stop_speaking")] }
        return groups.joined().first(where: { $0.ids.first?.lowercased() == lower })?.defaultArgs ?? [:]
    }

    /// An action from somebody's own file keeps its own words: "workspace.open_daily_notes" is "Workspace · Open daily notes".
    static func name(of id: String) -> String {
        let id = id.trimmingCharacters(in: .whitespacesAndNewlines)
        if everybody.ids.contains(id.lowercased()) { return everybody.name }
        if let known = groups.joined().first(where: { $0.ids.contains(id.lowercased()) }) { return known.name }
        var parts = id.split { ".:".contains($0) }.map { $0.split { "_- ".contains($0) }.joined(separator: " ") }.filter { !$0.isEmpty }
        if parts.count > 1, ["custom", "action"].contains(parts[0].lowercased()) { parts.removeFirst() }
        return parts.isEmpty ? "Your own" : parts.map { $0.prefix(1).uppercased() + $0.dropFirst() }.joined(separator: " · ")
    }

    /// The choices for what happens, with the one that's chosen now among them, whatever it is.
    static func options(now: String, canAllow: Bool = true) -> [ScreenLookDropdownOption<String>] {
        var options = groups.enumerated().flatMap { row, group in
            group.filter { canAllow || $0.ids[0] != "approve_pending" }.enumerated().map { place, action in
                ScreenLookDropdownOption(value: action.ids.contains(now) ? now : action.ids[0], label: action.name, isDividerBefore: row > 0 && place == 0)
            }
        }
        if !now.isEmpty, !options.contains(where: { $0.value == now }) {
            options.append(ScreenLookDropdownOption(value: now, label: name(of: now), isDividerBefore: true))
        }
        return options
    }
}

/// Open DATA trigger modality (zero closed enums!). Any custom string modality (e.g. `"midi_cc"`,
/// `"eye_gesture"`, `"foot_pedal"`, `"voice_phrase"`) round-trips and renders cleanly without code edits.
struct TriggerModality: Identifiable, Equatable, Hashable, Sendable {
    let id: String
    let name: String
    let symbol: String

    static let customSentinelID = "__custom_modality__"

    static let presets: [TriggerModality] = [
        TriggerModality(id: "voice_phrase", name: "Say", symbol: "quote.bubble"),
        TriggerModality(id: "silent_speech", name: "Mouth", symbol: "mouth"),
        TriggerModality(id: "hand_gesture", name: "Hand", symbol: "hand.raised"),
        TriggerModality(id: "eye_gesture", name: "Eye", symbol: "eye"),
        TriggerModality(id: "hotkey", name: "Keys", symbol: "keyboard"),
        TriggerModality(id: "sound", name: "Sound", symbol: "hands.clap"),
        TriggerModality(id: "hardware_button", name: "Button", symbol: "button.horizontal"),
    ]

    /// The hand gestures the camera recognises.
    static let hands = [(id: "pinch", name: "Pinch"), (id: "open_palm", name: "Open palm"), (id: "wrist_flick", name: "Wrist flick"),
                        (id: "two_finger_tap", name: "Two-finger tap"), (id: "point_and_hold", name: "Point and hold")]

    static func resolve(_ rawModality: String) -> TriggerModality {
        let normalized = rawModality.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if let preset = presets.first(where: { $0.id == normalized }) {
            return preset
        }
        let pretty = normalized
            .split { "_-.:".contains($0) }
            .map { $0.prefix(1).uppercased() + $0.dropFirst() }
            .joined(separator: " ")
        return TriggerModality(id: normalized, name: pretty.isEmpty ? "Custom" : pretty, symbol: "bolt")
    }
}

extension ProfileTriggerBinding {
    var normalizedModality: String {
        modality.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    var modalityInfo: TriggerModality {
        TriggerModality.resolve(modality)
    }

    /// The word, the gesture, the keys, the sound, or any custom sensor key itself.
    func title(sounds: [TriggerSound]) -> String {
        switch normalizedModality {
        case "voice_phrase", "silent_speech": return "“\(match_key)”"
        case "hand_gesture": return TriggerModality.hands.first { $0.id == match_key }?.name ?? displayLabel
        case "hotkey": return Shortcut(match_key.lowercased())?.display ?? match_key
        case "sound": return sounds.first { $0.id == match_key }?.name ?? displayLabel
        default:
            let trimmed = displayLabel
            return trimmed.isEmpty ? match_key : trimmed
        }
    }
}

// MARK: - The list

/// Everything that sets something off: what you say, show, press, clap, or wire from any custom sensor, and what then happens.
struct TriggersSection: View {
    @ObservedWhileSeen var store: ProfileTriggersStore
    let lesson: SoundLesson
    /// xdive's own shortcuts. A trigger can't have the same keys.
    var taken: [Shortcut?] = []
    @ViewState var open: ProfileTriggerBinding?
    @ObservedObject var camera = MultimodalGazeGesturesStore.shared

    static let emptyStateCopy = "No instant shortcuts yet. Just talk naturally to your AIs in any language, or add a custom word, sound, gesture, or hotkey that fires instantly."

    var body: some View {
        SettingsSection(title: "Shortcuts by voice, hand and sound") {
            if let problem = store.problem {
                NoticeLine(problem, symbol: "exclamationmark.triangle", isProblem: true, close: { store.problem = nil })
            }
            let rows = store.rows
            if rows.isEmpty && open == nil {
                Text(Self.emptyStateCopy)
                    .font(T.caption)
                    .foregroundStyle(P.ink2)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.vertical, 4)
            }
            ForEach(rows) { row in
                if open?.id == row.id {
                    form(row, isNew: false)
                } else {
                    let title = row.title(sounds: store.sounds)
                    SettingsRow(title: title, subtitle: TriggerAction.name(of: row.operation), leading: AnyView(SettingsIcon(symbol: row.modalityInfo.symbol, selected: false, size: 24))) {
                        HStack(spacing: ScreenLookMetrics.actionClusterSpacing) {
                            ScreenLookTactileButton(title: "Edit", variant: .secondary, accessibilityLabelText: "Edit \(title)") { edit(row) }
                            ScreenLookSwitchButton(isOn: isOn(row), accessibilityLabel: title)
                        }
                    }
                }
            }
            if let open, !rows.contains(where: { $0.id == open.id }) {
                form(open, isNew: true)
            } else {
                SettingsRow(title: "Your own") {
                    ScreenLookTactileButton(title: "Add", variant: .secondary, accessibilityLabelText: "Add your own shortcut") {
                        edit(ProfileTriggerBinding(label: "", match_key: "", operation: ""))
                    }
                }
            }
        }
    }

    private func edit(_ row: ProfileTriggerBinding) {
        store.readSounds()
        withAnimation(Theme.Motion.snappy) { open = row }
    }

    private func form(_ row: ProfileTriggerBinding, isNew: Bool) -> some View {
        let others = store.bindings.filter { $0.id != row.id && $0.normalizedModality == "hotkey" }.map { Shortcut($0.match_key.lowercased()) }
        return TriggerForm(store: store, lesson: lesson, taken: taken + others, before: isNew ? nil : row, draft: row) { kept in
            if let kept, isNew, kept.normalizedModality == "hand_gesture", kept.enabled, !camera.handGesturesEnabled {
                camera.setHandGesturesEnabled(true)
            }
            withAnimation(Theme.Motion.snappy) { open = nil }
        }
        .id(row.id)
    }

    /// A gesture is on only while the camera looks for hands, so switching one on lets it look.
    private func isOn(_ row: ProfileTriggerBinding) -> Binding<Bool> {
        let isGesture = row.normalizedModality == "hand_gesture"
        return Binding(get: { row.enabled && (!isGesture || camera.handGesturesEnabled) }, set: { on in
            var row = row
            row.enabled = on
            guard store.keep(row) else { return }
            if on, isGesture, !camera.handGesturesEnabled { camera.setHandGesturesEnabled(true) }
        })
    }
}

/// One trigger, new or changed: what sets it off, and what happens then.
struct TriggerForm: View {
    let store: ProfileTriggersStore
    @ObservedObject var lesson: SoundLesson
    let taken: [Shortcut?]
    /// The trigger as it was. Nil for a new one.
    let before: ProfileTriggerBinding?
    @ViewState var draft: ProfileTriggerBinding
    @ViewState var teaches = false
    @ViewState private var newSound = ""
    @ViewState private var customModality = false
    @ViewState private var problem: String?
    /// With the trigger that was kept, or nil.
    let close: (ProfileTriggerBinding?) -> Void

    private static let newSoundID = "record your own"

    private var isPresetModality: Bool {
        TriggerModality.presets.contains { $0.id == draft.normalizedModality }
    }

    var body: some View {
        SettingsAddForm(press: before == nil ? "Add" : "Save", canAdd: canKeep, problem: problem ?? lesson.problem,
                        remove: before?.custom == true ? { if store.remove(id: draft.id) { close(nil) } } : nil, cancel: { close(nil) }, add: keep) {
            HStack(spacing: Theme.Space.s8) {
                let presets = TriggerModality.presets.filter { $0.id != "silent_speech" || draft.normalizedModality == $0.id || !taughtWords.isEmpty }
                let options = presets.map { ($0.id, $0.name) } + [(TriggerModality.customSentinelID, "Custom…")]
                ScreenLookDropdown(selection: modalitySelection, simpleOptions: options, placeholder: "How", minWidth: 112, maxWidth: 132, popoverMinWidth: 160, accessibilityLabel: "How")
                what.frame(maxWidth: .infinity, alignment: .leading)
            }
            if customModality || !isPresetModality {
                ScreenLookTextField(placeholder: "Modality (e.g. midi_cc, foot_pedal)", text: $draft.modality, onSubmit: keep)
            }
            if teaches {
                newSoundRow
                    .background { RecordingSight(stop: lesson.stop) }
                    .onDisappear(perform: lesson.stop)
            }
            ScreenLookDropdown(selection: $draft.operation, options: TriggerAction.options(now: draft.operation, canAllow: canAllow), placeholder: "What happens",
                               maxWidth: .infinity, popoverMinWidth: 280, accessibilityLabel: "What happens")
        }
    }

    @ViewBuilder private var what: some View {
        switch draft.normalizedModality {
        case "voice_phrase": ScreenLookTextField(placeholder: "Any word or phrase", text: $draft.match_key, onSubmit: keep)
        case "silent_speech": pick("Word", taughtWords.map { ($0, $0) })
        case "hand_gesture": pick("Gesture", TriggerModality.hands.map { ($0.id, $0.name) })
        case "hotkey":
            ShortcutRecorder(current: Shortcut(draft.match_key.lowercased()), others: taken, clearable: false, startsAtOnce: true) { keys in
                problem = keys?.written == nil ? "That key can't be used here. Try another one." : nil
                draft.match_key = keys?.written ?? ""
            }
        case "sound": pick("Sound", store.sounds.map { ($0.id, $0.name) } + [(Self.newSoundID, "Record your own")])
        default: ScreenLookTextField(placeholder: "Event or match key (e.g. double_blink, cc64:127)", text: $draft.match_key, onSubmit: keep)
        }
    }

    private func pick(_ name: String, _ choices: [(value: String, label: String)]) -> some View {
        ScreenLookDropdown(selection: Binding(get: { teaches ? Self.newSoundID : draft.match_key }, set: { choice in
            teaches = choice == Self.newSoundID
            draft.match_key = teaches ? "" : choice
        }), simpleOptions: choices, placeholder: name, maxWidth: .infinity, accessibilityLabel: name)
    }

    private var newSoundRow: some View {
        HStack(spacing: Theme.Space.s8) {
            if let heard = lesson.heard {
                ProgressRing(progress: Double(heard) / Double(SoundLesson.times), tint: P.ink)
                Text(heard == 0 ? "Make the sound \(SoundLesson.times) times" : "\(SoundLesson.times - heard) more").font(T.body).foregroundStyle(P.ink)
                Spacer(minLength: 0)
                ScreenLookTactileButton(title: "Stop", variant: .secondary, action: lesson.stop)
            } else {
                ScreenLookTextField(placeholder: "Name (e.g. Pen click)", text: $newSound, onSubmit: record)
                ScreenLookTactileButton(title: "Record", symbol: "mic", variant: .secondary, action: record).disabled(newSound.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
    }

    private var modalitySelection: Binding<String> {
        Binding(
            get: { (customModality || !isPresetModality) ? TriggerModality.customSentinelID : draft.normalizedModality },
            set: { next in
                lesson.stop()
                if next == TriggerModality.customSentinelID {
                    customModality = true
                    if isPresetModality { draft.modality = "" }
                    problem = nil
                    return
                }
                customModality = false
                guard next != draft.normalizedModality else { return }
                (draft.modality, draft.match_key, teaches, problem) = (next, next == before?.normalizedModality ? before?.match_key ?? "" : "", false, nil)
            }
        )
    }

    private var taughtWords: [String] { HeadphoneSilentSpeechBridge.shared.templates.map(\.word) }

    /// A key press sounds like a snap, so the sounds xdive comes with never say yes for a person.
    private var canAllow: Bool { draft.normalizedModality != "sound" || store.sounds.contains { $0.id == draft.match_key && $0.isOwn } }

    private var canKeep: Bool {
        !draft.modality.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !draft.match_key.trimmingCharacters(in: .whitespaces).isEmpty
            && !draft.operation.isEmpty
            && (canAllow || TriggerAction.name(of: draft.operation) != TriggerAction.name(of: "approve_pending"))
    }

    private func record() {
        guard !newSound.trimmingCharacters(in: .whitespaces).isEmpty, lesson.heard == nil else { return }
        problem = nil
        Task {
            guard let id = await lesson.learn(newSound) else { return }
            store.readSounds()
            (draft.match_key, teaches, newSound) = (id, false, "")
        }
    }

    private func keep() {
        guard canKeep else { return }
        draft.modality = draft.modality.trimmingCharacters(in: .whitespacesAndNewlines)
        draft.match_key = draft.match_key.trimmingCharacters(in: .whitespaces)
        draft.label = isPresetModality ? draft.title(sounds: store.sounds) : (draft.label.isEmpty ? draft.match_key : draft.label)
        guard store.keep(draft) else { return }
        close(draft)
    }
}

// MARK: - A sound of your own

/// A sound xdive knows: one it comes with, or one the person taught it.
struct TriggerSound: Identifiable, Equatable {
    let id, name: String
    /// What it does without a trigger. The sounds xdive comes with have one.
    let action: String
    let isOwn: Bool

    /// The sounds xdive comes with and the person's own, which the service keeps beside the triggers.
    static func known(in folder: URL) -> [TriggerSound] {
        struct Sounds: Decodable {
            struct One: Decodable { let id: String, label, action: String? }
            let templates: [One]
        }
        func read(_ file: Data?, isOwn: Bool) -> [TriggerSound] {
            (file.flatMap { try? JSONDecoder().decode(Sounds.self, from: $0) }?.templates ?? [])
                .map { TriggerSound(id: $0.id, name: $0.label ?? TriggerAction.name(of: $0.id), action: $0.action ?? "", isOwn: isOwn) }
        }
        let own = read(try? Data(contentsOf: folder.appendingPathComponent("sound-gestures.json")), isOwn: true)
        return read(OpenToolDataLocator.discoverJSON(relativePath: "tools/capture-and-play-live-audio/read-data/sound-gestures.json"), isOwn: false)
            .filter { shipped in !own.contains { $0.id == shipped.id } } + own
    }
}

/// A recording must stop even if its page stays mounted in a hidden window or scrolls out of sight.
struct RecordingSight: NSViewRepresentable {
    let stop: () -> Void
    func makeNSView(context: Context) -> Listener { Listener() }
    func updateNSView(_ view: Listener, context: Context) { view.stop = stop }

    final class Listener: NSView {
        var stop: () -> Void = {}
        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            let center = NotificationCenter.default
            center.removeObserver(self)
            guard let window else { return stop() }
            center.addObserver(self, selector: #selector(check), name: NSWindow.didChangeOcclusionStateNotification, object: window)
            if let clip = enclosingScrollView?.contentView {
                center.addObserver(self, selector: #selector(check), name: NSView.boundsDidChangeNotification, object: clip)
            }
        }

        @objc private func check() {
            if window?.occlusionState.contains(.visible) != true || isHiddenOrHasHiddenAncestor || visibleRect.isEmpty { stop() }
        }
    }
}

/// Teaches xdive a sound: it hears it three times, and the service learns it.
@MainActor final class SoundLesson: ObservableObject {
    typealias Listen = (_ hear: @escaping ([Int16]) -> Void, _ failed: @escaping @Sendable (Error) -> Void) -> () -> Void

    static let times = 3
    /// How often it was heard. Nil while nobody teaches.
    @Published private(set) var heard: Int?
    @Published private(set) var problem: String?

    private let ask: ([String: Any]) async throws -> [String: Any]
    private let listen: Listen
    private let mayListen: () async -> Bool
    private let canRecord: () -> Bool
    private var stopListening: (() -> Void)?
    private var lesson: Task<String?, Never>?

    init(ask: @escaping ([String: Any]) async throws -> [String: Any], listen: @escaping Listen, mayListen: @escaping () async -> Bool = SoundLesson.mayListen,
         canRecord: @escaping () -> Bool = { true }) {
        self.canRecord = canRecord
        (self.ask, self.listen, self.mayListen) = (ask, listen, mayListen)
    }

    /// Whoever said no to macOS once gets to the switch for it.
    private static func mayListen() async -> Bool {
        let yes = await AVCaptureDevice.requestAccess(for: .audio)
        if !yes { PermissionsModel.open("Privacy_Microphone") }
        return yes
    }

    /// The id of the new sound. Nil when it was stopped or didn't work.
    func learn(_ name: String) async -> String? {
        stop()
        let new = Task { await hear(name.trimmingCharacters(in: .whitespaces)) }
        lesson = new
        return await new.value
    }

    func stop() {
        guard lesson != nil else { return }
        lesson?.cancel()
        finishListening()
        (lesson, problem) = (nil, nil)
    }

    private func finishListening() {
        stopListening?()
        stopListening = nil
        heard = nil
    }

    private func hear(_ name: String) async -> String? {
        guard canRecord(), !Task.isCancelled else { return nil }
        guard await mayListen() else {
            guard !Task.isCancelled else { return nil }
            problem = "Turn on the microphone for xdive, then record again."
            return nil
        }
        guard canRecord(), !Task.isCancelled else { return nil }
        let (sounds, found) = AsyncThrowingStream.makeStream(of: [Int16].self, throwing: Error.self)
        var cut = SoundCut()
        do {
            let new = try await ask(["op": "sound_gesture_record_start", "label": name, "required_takes": Self.times, "sample_rate": SoundCut.rate])
            guard canRecord(), !Task.isCancelled else { return nil }
            heard = 0
            stopListening = listen({ if let sound = cut.hear($0) { found.yield(sound) } }, { found.finish(throwing: $0) })
            defer { if !Task.isCancelled { finishListening() } }
            for try await sound in sounds {
                guard !Task.isCancelled else { return nil }
                let take = sound.withUnsafeBytes { Data($0) }.base64EncodedString()
                // The service says no to a sound it can't use. Then the next one counts.
                do { _ = try await ask(["op": "sound_gesture_record_sample", "pcm16_b64": take, "sample_rate": SoundCut.rate]) } catch BrainControlSocketError.serverError { continue }
                guard !Task.isCancelled else { return nil }
                heard = (heard ?? 0) + 1
                if heard == Self.times { break }
            }
            guard !Task.isCancelled, heard == Self.times else { return nil }
            finishListening()
            _ = try await ask(["op": "sound_gesture_record_save"])
            return Task.isCancelled ? nil : new["id"] as? String
        } catch {
            guard !Task.isCancelled else { return nil }
            problem = "That didn't work. \(error.localizedDescription)"
            return nil
        }
    }
}

/// Cuts one short sound out of what the microphone hears: from its first loud moment to a quarter of a second of quiet.
struct SoundCut {
    static let rate = 24_000
    private static let moment = rate / 50, longest = 3 * rate, quietMoments = 12

    private var waiting: [Int16] = [], sound: [Int16] = []
    private var quiet = 0
    private var tooLong = false
    /// How quiet the room is. It rises slowly, so a fan that starts doesn't count as a sound forever.
    private var hush = Double.infinity

    mutating func hear(_ samples: [Int16]) -> [Int16]? {
        waiting += samples
        while waiting.count >= Self.moment {
            let now = Array(waiting.prefix(Self.moment))
            waiting.removeFirst(Self.moment)
            let loudness = (now.reduce(0.0) { $0 + Double($1) * Double($1) } / Double(now.count)).squareRoot() / Double(Int16.max)
            hush = min(loudness, hush * 1.01)
            let isLoud = loudness >= max(0.02, hush * 4)
            guard isLoud || !sound.isEmpty || tooLong else { continue }
            quiet = isLoud ? 0 : quiet + 1
            if !tooLong { sound += now }
            if quiet == Self.quietMoments {
                defer { (sound, quiet, tooLong) = ([], 0, false) }
                if !tooLong { return sound }
            } else if sound.count >= Self.longest {
                // Wait for the same sound to end. Its tail is not a new sample.
                sound = []
                tooLong = true
            }
        }
        return nil
    }
}
