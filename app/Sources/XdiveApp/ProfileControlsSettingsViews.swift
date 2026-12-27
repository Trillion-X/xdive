import AppKit
import AVFoundation
import ScreenLookMacChrome
import SwiftUI
import TrillionScreens
import UniformTypeIdentifiers
import XdiveClient
import XdiveCore

// MARK: - Subtle Party Presence Pill (`Open / Knock / Lock`, Zero-Clutter, Zero-Truncation)

struct PartyPresencePill: View {
    @ObservedObject var controller: PartyPresenceController
    var compactIconOnly: Bool = false

    @ViewState private var pickerPresented = false
    @Environment(\.colorScheme) private var colorScheme

    private var descriptor: PartyModeDescriptor {
        controller.currentDescriptor
    }

    private var tintColor: Color {
        switch controller.effectiveMode {
        case "open": return P.landed
        case "lock": return P.cutaway
        default: return P.ink2
        }
    }

    var body: some View {
        ScreenLookTactileButton(
            title: compactIconOnly ? nil : descriptor.plainLabel,
            symbol: descriptor.symbol,
            variant: .subtle,
            isOpen: pickerPresented,
            tint: tintColor,
            tooltip: "Screen access: \(descriptor.plainLabel) — \(descriptor.summary)",
            accessibilityLabelText: "Screen access: \(descriptor.plainLabel)"
        ) {
            pickerPresented.toggle()
        }
        .popover(isPresented: $pickerPresented, arrowEdge: .bottom) {
            ScreenOpener.open("screen:xdive/screen-access-popover") {
                PartyPresenceHoverContent(controller: controller) {
                    pickerPresented = false
                }
            }
        }
    }
}

/// Who may come onto the screen: the same card at the hand in the menu and in Settings.
struct PartyPresenceHoverContent: View {
    @ObservedObject var controller: PartyPresenceController
    var onSelectMode: (() -> Void)? = nil

    var body: some View {
        MenuCard("Screen access", isNarrow: true) {
            MenuCardLines {
                ForEach(controller.availableModes) { mode in
                    ScreenLookMenuRow(label: mode.plainLabel, symbol: mode.symbol, isSelected: controller.mode == mode.id) {
                        onSelectMode?()
                        Task { await controller.setMode(mode.id) }
                    }
                    .accessibilityHint(mode.summary)
                }
            }
        }
    }
}

// MARK: - Settings Section 2: Unified Sound Effects, Chimes & Quiet Schedules (Single Owner)

enum SoundEffectsSettingsActions {
    @MainActor
    @discardableResult
    static func selectPack(_ nextPackID: String, on engine: SoundFeedbackEngine) -> Bool {
        let changed = engine.packID != nextPackID
        engine.packID = nextPackID
        guard changed,
              engine.enabled,
              nextPackID.lowercased() != SoundFeedbackEngine.silentPackID else {
            return false
        }
        let previewEvent = engine.catalogEvents.first?.eventID ?? .coordinatorReply
        return engine.preview(previewEvent)
    }

    static func cleanPlayRuleLabel(_ descriptor: SoundCuePlayRuleDescriptor) -> String {
        switch descriptor.id.lowercased() {
        case "when_chat_closed": return "When chat is closed"
        case "when_chat_open": return "When chat is open"
        case "always": return "Always"
        case "off": return "Off"
        default: return descriptor.label
        }
    }
}

struct ChimesAndSchedulesSettingsSection: View {
    @ObservedWhileSeen var store: ChimesAndSchedulesStore
    @ObservedWhileSeen var engine: SoundFeedbackEngine = .shared
    var actors: [ActorSeen] = []

    private static let snoozeChoices: [(value: String, label: String, seconds: TimeInterval)] = [
        ("off", "Off", 0),
        ("30m", "30 minutes", 1_800),
        ("1h", "1 hour", 3_600),
        ("4h", "4 hours", 14_400),
    ]

    private var outputOptions: [ScreenLookDropdownOption<String>] {
        [ScreenLookDropdownOption(value: "", label: "The one your Mac uses", symbol: "speaker.wave.2")]
            + engine.player.outputDevices.map { device in
                ScreenLookDropdownOption(
                    value: device.uid,
                    label: device.name,
                    symbol: device.transport == "bluetooth" || device.transport == "wired_headphones" ? "headphones" : "speaker.wave.2"
                )
            }
    }

    private var snoozeValue: String {
        guard let until = engine.snoozedUntil, until > Date() else { return "off" }
        return "active"
    }

    private var snoozeOptions: [ScreenLookDropdownOption<String>] {
        var options = Self.snoozeChoices.map { ScreenLookDropdownOption(value: $0.value, label: $0.label) }
        if let until = engine.snoozedUntil, until > Date() {
            let time = DateFormatter.localizedString(from: until, dateStyle: .none, timeStyle: .short)
            options.append(ScreenLookDropdownOption(value: "active", label: "Until \(time)", isEnabled: false))
        }
        return options
    }

    private func setSnooze(_ value: String) {
        guard let choice = Self.snoozeChoices.first(where: { $0.value == value }), choice.seconds > 0 else {
            engine.clearSnooze()
            return
        }
        engine.snooze(for: choice.seconds)
    }

    private var aiOptions: [ScreenLookDropdownOption<String>] {
        actors.map { ScreenLookDropdownOption(value: $0.name, label: $0.name) }
    }

    @ViewState private var presets: [ChimePresetDescriptor] = SoundFeedbackEngine.shared.chimePresets
    @ViewState private var localSoundFiles: [DiscoveredSoundFile] = []
    @ViewState private var previewingRuleID: String? = nil
    @ViewState private var soundPickerRuleID: String? = nil

    @ViewState private var showingAddChime = false
    @ViewState private var chimeEventDraft = ""
    @ViewState private var chimeScopeDraft = "*"
    @ViewState private var chimeModeDraft = "preconfigured"
    @ViewState private var chimeAssetDraft = "chime:soft-marimba"

    @ViewState private var showingAddSchedule = false
    @ViewState private var schedLabelDraft = ""
    @ViewState private var schedStartDraft = "22:00"
    @ViewState private var schedEndDraft = "08:00"
    @ViewState private var schedPostureDraft = "dnd"

    private let soundModeOptions: [(String, String)] = [
        ("preconfigured", "From the list"),
        ("custom_file", "My own file"),
        ("silent", "No sound"),
    ]

    private var packOptions: [ScreenLookDropdownOption<String>] {
        let builtIns = engine.availablePacks.filter(\.isBuiltIn)
        let customPacks = engine.availablePacks.filter { !$0.isBuiltIn }
        var opts = builtIns.map { pack in
            ScreenLookDropdownOption(
                value: pack.id,
                label: pack.label,
                subtitle: pack.description,
                symbol: pack.isSilent ? "speaker.slash" : (pack.id == SoundFeedbackEngine.customPackID ? "folder" : "music.note")
            )
        }
        for (idx, pack) in customPacks.enumerated() {
            opts.append(
                ScreenLookDropdownOption(
                    value: pack.id,
                    label: pack.label,
                    subtitle: pack.description,
                    symbol: "folder.badge.plus",
                    isDividerBefore: idx == 0
                )
            )
        }
        return opts
    }

    private var globalRuleOptions: [ScreenLookDropdownOption<SoundCuePlayRuleID>] {
        engine.catalogPlayRules.map { rule in
            ScreenLookDropdownOption(
                value: rule.ruleID,
                label: SoundEffectsSettingsActions.cleanPlayRuleLabel(rule),
                subtitle: rule.description,
                symbol: rule.symbol
            )
        }
    }

    private func perEventRuleOptions() -> [ScreenLookDropdownOption<SoundCueEventRuleSelection>] {
        var opts: [ScreenLookDropdownOption<SoundCueEventRuleSelection>] = [
            ScreenLookDropdownOption(
                value: .inheritGlobal,
                label: "Same as above",
                symbol: "arrow.uturn.backward"
            )
        ]
        for (idx, rule) in engine.catalogPlayRules.enumerated() {
            opts.append(
                ScreenLookDropdownOption(
                    value: .explicit(rule.ruleID),
                    label: SoundEffectsSettingsActions.cleanPlayRuleLabel(rule),
                    subtitle: rule.description,
                    symbol: rule.symbol,
                    isDividerBefore: idx == 0
                )
            )
        }
        return opts
    }

    private func displayAssetLabel(for rule: ChimeRuleItem) -> String {
        if rule.sound_mode == "silent" { return "No sound" }
        let canonical = engine.chimeURI(forSavedName: rule.sound_asset) ?? rule.sound_asset
        if let preset = presets.first(where: { $0.id == canonical }) {
            return preset.label
        }
        if rule.sound_asset.contains("/") {
            return URL(fileURLWithPath: rule.sound_asset).lastPathComponent
        }
        return rule.sound_asset.isEmpty ? "Soft Marimba" : rule.sound_asset
    }

    private func previewChime(_ rule: ChimeRuleItem) {
        guard rule.sound_mode != "silent" else { return }
        _ = engine.preview(rule: rule)
        withAnimation(Theme.Motion.snappy) {
            previewingRuleID = rule.id
        }
        let targetID = rule.id
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(650))
            if previewingRuleID == targetID {
                withAnimation(Theme.Motion.snappy) {
                    previewingRuleID = nil
                }
            }
        }
    }

    var body: some View {
        let isMuted = !engine.enabled || engine.packID == SoundFeedbackEngine.silentPackID
        SettingsSection(title: "Sounds") {
            SettingsToggleRow(
                title: "Play sounds",
                help: SettingsHelpCatalog.soundEffects,
                isOn: $engine.enabled
            )

            SettingsRow(
                title: "Which sounds"
            ) {
                ScreenLookDropdown(
                    selection: Binding(
                        get: { engine.packID },
                        set: { nextPackID in
                            SoundEffectsSettingsActions.selectPack(nextPackID, on: engine)
                        }
                    ),
                    options: packOptions,
                    placeholder: "Crisp Glass",
                    minWidth: 168,
                    maxWidth: 236,
                    popoverMinWidth: 264,
                    accessibilityLabel: "Which sounds"
                )
            }
            .disabled(!engine.enabled)
            .opacity(engine.enabled ? 1.0 : 0.52)

            SettingsRow(title: "Volume") {
                ScreenLookSliderRow(
                    value: $engine.volume,
                    minLabel: "0%",
                    maxLabel: "100%",
                    valueText: "\(Int((engine.volume * 100).rounded()))%",
                    sliderWidth: 132,
                    accessibilityLabel: "How loud sounds are"
                )
            }
            .disabled(isMuted)
            .opacity(isMuted ? 0.52 : 1.0)

            SettingsRow(
                title: "When sounds play"
            ) {
                ScreenLookDropdown(
                    selection: $engine.globalPlayRule,
                    options: globalRuleOptions,
                    placeholder: "When chat is closed",
                    minWidth: 176,
                    maxWidth: 236,
                    popoverMinWidth: 264,
                    accessibilityLabel: "When sounds play"
                )
            }
            .disabled(isMuted)
            .opacity(isMuted ? 0.52 : 1.0)

            SettingsRow(title: "Where they play") {
                ScreenLookDropdown(
                    selection: Binding(
                        get: { engine.outputDeviceUID },
                        set: { engine.selectOutput(uid: $0) }
                    ),
                    options: outputOptions,
                    placeholder: "The one your Mac uses",
                    minWidth: 168,
                    maxWidth: 236,
                    popoverMinWidth: 264,
                    accessibilityLabel: "Where sounds play"
                )
            }
            .disabled(isMuted)
            .opacity(isMuted ? 0.52 : 1.0)

            SettingsToggleRow(title: "Only with headphones on", isOn: $engine.headphonesOnly)
                .disabled(isMuted)
                .opacity(isMuted ? 0.52 : 1.0)

            SettingsRow(title: "No sounds for a while") {
                ScreenLookDropdown(
                    selection: Binding(
                        get: { snoozeValue },
                        set: { setSnooze($0) }
                    ),
                    options: snoozeOptions,
                    placeholder: "Off",
                    minWidth: 168,
                    maxWidth: 236,
                    popoverMinWidth: 264,
                    accessibilityLabel: "No sounds for a while"
                )
            }
            .disabled(isMuted)
            .opacity(isMuted ? 0.52 : 1.0)

            ForEach(engine.catalogEvents) { eventDesc in
                soundCueEventRow(for: eventDesc, muted: isMuted)
            }

            SettingsRow(
                title: "Your own sounds"
            ) {
                HStack(spacing: ScreenLookControlMetrics.gap) {
                    ScreenLookTactileButton(
                        title: "Look again",
                        symbol: "arrow.clockwise",
                        variant: .secondary,
                        tooltip: "Look for new sounds in your folder"
                    ) {
                        engine.refreshAvailablePacks()
                        localSoundFiles = engine.localSoundFiles
                    }
                    ScreenLookTactileButton(
                        title: "Open folder",
                        symbol: "folder",
                        variant: .secondary,
                        tooltip: "Open the folder for your own sounds"
                    ) {
                        engine.openUserSoundsFolder()
                    }
                }
            }
        }
        .refreshesWhenSeen {
            engine.refreshAvailablePacks()
            localSoundFiles = engine.localSoundFiles
        }

        SettingsSection(title: "Sound for one AI") {
            SettingsRow(title: "Sound for one AI") {
                ScreenLookDropdown(
                    selection: Binding(
                        get: { "" },
                        set: { name in
                            guard !name.isEmpty else { return }
                            store.addChime(eventKind: "task_finished", actorScope: name, soundMode: "preconfigured", soundAsset: "chime:soft-marimba")
                        }
                    ),
                    options: aiOptions,
                    placeholder: "Choose an AI",
                    minWidth: 168,
                    maxWidth: 236,
                    popoverMinWidth: 264,
                    accessibilityLabel: "Sound for one AI"
                )
            }

            ForEach(store.chimes) { rule in
                let isSilent = rule.sound_mode == "silent"
                let isPlaying = previewingRuleID == rule.id
                let scopeLabel = rule.actor_scope == "*" ? "All AIs" : rule.actor_scope
                let assetLabel = displayAssetLabel(for: rule)

                SettingsRow(
                    title: ScreenLookLabels.chimeEvent(rule.event_kind),
                    subtitle: "\(scopeLabel) · \(assetLabel)"
                ) {
                    HStack(spacing: ScreenLookMetrics.actionClusterSpacing) {
                        ScreenLookTactileButton(
                            symbol: isPlaying ? "speaker.wave.2.fill" : "play.fill",
                            variant: .subtle,
                            isActive: isPlaying,
                            tooltip: isSilent ? "No sound is picked" : "Play \(assetLabel)",
                            accessibilityLabelText: "Play the sound for \(rule.event_kind)"
                        ) {
                            previewChime(rule)
                        }
                        .disabled(isSilent)

                        ScreenLookSegmentedControl(
                            selection: Binding(
                                get: { rule.sound_mode },
                                set: { nextMode in
                                    var updated = rule
                                    updated.sound_mode = nextMode
                                    if nextMode == "silent" {
                                        updated.sound_asset = ""
                                    } else if nextMode == "preconfigured", updated.sound_asset.isEmpty {
                                        updated.sound_asset = "chime:soft-marimba"
                                    }
                                    store.updateChime(updated)
                                }
                            ),
                            options: soundModeOptions,
                            accessibilityLabel: "Kind of sound for \(rule.event_kind)"
                        )
                        .frame(width: 168)

                        if !isSilent {
                            ScreenLookTactileButton(
                                symbol: rule.sound_mode == "custom_file" ? "folder" : "music.note.list",
                                variant: .secondary,
                                isActive: soundPickerRuleID == rule.id,
                                tooltip: "Choose a sound",
                                accessibilityLabelText: "Choose sound for \(rule.event_kind)"
                            ) {
                                localSoundFiles = engine.localSoundFiles
                                soundPickerRuleID = (soundPickerRuleID == rule.id) ? nil : rule.id
                            }
                            .popover(
                                isPresented: Binding(
                                    get: { soundPickerRuleID == rule.id },
                                    set: { if !$0 && soundPickerRuleID == rule.id { soundPickerRuleID = nil } }
                                ),
                                arrowEdge: .bottom
                            ) {
                                ScreenOpener.open("screen:xdive/chime-sound-popover") { soundLibraryPopover(for: rule) }
                            }
                        }

                        ScreenLookSwitchButton(
                            isOn: Binding(
                                get: { rule.enabled },
                                set: { on in
                                    var updated = rule
                                    updated.enabled = on
                                    store.updateChime(updated)
                                }
                            ),
                            accessibilityLabel: "Play a sound for \(rule.event_kind)"
                        )
                    }
                }
            }

            if showingAddChime {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 8) {
                        ScreenLookTextField(placeholder: "What happens (e.g. Work is done)", text: $chimeEventDraft)
                        ScreenLookTextField(placeholder: "Name of the AI (* is all of them)", text: $chimeScopeDraft)
                            .frame(width: 136)
                    }
                    HStack(spacing: 8) {
                        ScreenLookDropdown(
                            selection: $chimeAssetDraft,
                            options: presets.map {
                                ScreenLookDropdownOption(value: $0.id, label: $0.label, subtitle: $0.description, symbol: "bell")
                            },
                            placeholder: "Choose a sound",
                            minWidth: 160,
                            maxWidth: 220,
                            accessibilityLabel: "Sound"
                        )
                        ScreenLookTactileButton(title: "File…", symbol: "folder", variant: .secondary, tooltip: "Choose a sound file from this Mac") {
                            pickAudioFile { path in
                                chimeModeDraft = "custom_file"
                                chimeAssetDraft = path
                            }
                        }
                        Spacer()
                        ScreenLookTactileButton(title: "Cancel", variant: .secondary) {
                            showingAddChime = false
                        }
                        ScreenLookTactileButton(title: "Add", variant: .primary) {
                            store.addChime(
                                eventKind: chimeEventDraft,
                                actorScope: chimeScopeDraft,
                                soundMode: chimeModeDraft,
                                soundAsset: chimeAssetDraft
                            )
                            chimeEventDraft = ""
                            showingAddChime = false
                        }
                        .disabledWhen(chimeEventDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                }
                .padding(.horizontal, ScreenLookMetrics.rowHorizontalPadding)
                .padding(.vertical, 10)
            } else {
                SettingsRow(
                    title: "Sound for something else"
                ) {
                    ScreenLookTactileButton(
                        title: "Add sound",
                        symbol: "plus",
                        variant: .secondary,
                        tooltip: "Add a sound for something that happens"
                    ) {
                        chimeEventDraft = ""
                        chimeScopeDraft = "*"
                        chimeModeDraft = "preconfigured"
                        chimeAssetDraft = presets.first?.id ?? "chime:soft-marimba"
                        withAnimation(Theme.Motion.snappy) { showingAddChime = true }
                    }
                }
            }
        }

        SettingsSection(title: "Quiet hours") {
            ForEach(store.schedules) { sched in
                SettingsRow(
                    title: sched.label,
                    subtitle: "\(sched.start_hhmm)–\(sched.end_hhmm) · \(ScreenLookLabels.scheduleDays(sched.days)) · \(ScreenLookLabels.schedulePosture(sched.posture))"
                ) {
                    HStack(spacing: ScreenLookMetrics.actionClusterSpacing) {
                        ScreenLookTactileButton(
                            symbol: "trash",
                            variant: .destructive,
                            tooltip: "Remove these quiet hours",
                            accessibilityLabelText: "Remove \(sched.label)"
                        ) {
                            store.removeSchedule(id: sched.id)
                        }

                        ScreenLookSwitchButton(
                            isOn: Binding(
                                get: { sched.enabled },
                                set: { on in
                                    var updated = sched
                                    updated.enabled = on
                                    store.updateSchedule(updated)
                                }
                            ),
                            accessibilityLabel: "Use \(sched.label)"
                        )
                    }
                }
            }

            if showingAddSchedule {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 8) {
                        ScreenLookTextField(placeholder: "Name (e.g. Evening)", text: $schedLabelDraft)
                        ScreenLookTextField(placeholder: "What happens then (Do Not Disturb)", text: $schedPostureDraft)
                            .frame(width: 132)
                    }
                    HStack(spacing: 8) {
                        ScreenLookTextField(placeholder: "Start (22:00)", text: $schedStartDraft)
                            .frame(width: 96)
                        Text("to")
                            .font(T.caption)
                            .foregroundStyle(P.ink3)
                        ScreenLookTextField(placeholder: "End (08:00)", text: $schedEndDraft)
                            .frame(width: 96)
                        Spacer()
                        ScreenLookTactileButton(title: "Cancel", variant: .secondary) {
                            showingAddSchedule = false
                        }
                        ScreenLookTactileButton(title: "Add", variant: .primary) {
                            store.addSchedule(
                                label: schedLabelDraft,
                                days: ["mon", "tue", "wed", "thu", "fri"],
                                startHHMM: schedStartDraft,
                                endHHMM: schedEndDraft,
                                posture: schedPostureDraft
                            )
                            schedLabelDraft = ""
                            showingAddSchedule = false
                        }
                        .disabledWhen(
                            schedLabelDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                                || AvailabilityScheduleWindow.minutes(schedStartDraft) == nil
                                || AvailabilityScheduleWindow.minutes(schedEndDraft) == nil
                        )
                    }
                }
                .padding(.horizontal, ScreenLookMetrics.rowHorizontalPadding)
                .padding(.vertical, 10)
            } else {
                SettingsRow(
                    title: "Quiet hours"
                ) {
                    ScreenLookTactileButton(
                        title: "Add quiet hours",
                        symbol: "plus",
                        variant: .secondary,
                        tooltip: "Add a time when xdive stays quiet"
                    ) {
                        schedLabelDraft = ""
                        schedStartDraft = "22:00"
                        schedEndDraft = "08:00"
                        schedPostureDraft = "dnd"
                        withAnimation(Theme.Motion.snappy) { showingAddSchedule = true }
                    }
                }
            }
        }
    }

    /// Every sound a chime can have. A press takes it, and it plays.
    func soundLibraryPopover(for rule: ChimeRuleItem) -> some View {
        let canonical = engine.chimeURI(forSavedName: rule.sound_asset) ?? rule.sound_asset
        func take(_ asset: String, as mode: String) {
            var updated = rule
            (updated.sound_mode, updated.sound_asset) = (mode, asset)
            store.updateChime(updated)
            previewChime(updated)
        }
        return MenuCard(isNarrow: true) {
            MenuCardLines(high: 300) {
                ForEach(presets) { sound in
                    ScreenLookMenuRow(label: sound.label, isSelected: rule.sound_mode == "preconfigured" && canonical == sound.id) { take(sound.id, as: "preconfigured") }
                }
                ForEach(localSoundFiles.prefix(8)) { file in
                    ScreenLookMenuRow(label: file.name, isSelected: rule.sound_mode == "custom_file" && rule.sound_asset == file.path) { take(file.path, as: "custom_file") }
                }
            }
            MenuCardLines(isApart: true) {
                ScreenLookMenuRow(label: "Choose a file…") {
                    soundPickerRuleID = nil
                    pickAudioFile { take($0, as: "custom_file") }
                }
            }
        }
    }

    @ViewBuilder
    private func soundCueEventRow(for eventDesc: SoundCueEventDescriptor, muted: Bool) -> some View {
        let event = eventDesc.eventID
        let hasCustomFile = engine.customEventFiles[event.rawValue] != nil
        let hasOverride = engine.hasCustomOverride(for: event)
        SettingsRow(
            title: eventDesc.label,
            subtitle: engine.sourceLabel(for: event)
        ) {
            HStack(spacing: ScreenLookMetrics.actionClusterSpacing) {
                ScreenLookDropdown(
                    selection: Binding(
                        get: { engine.ruleSelection(for: event) },
                        set: { engine.setRuleSelection($0, for: event) }
                    ),
                    options: perEventRuleOptions(),
                    placeholder: "Same as above",
                    minWidth: 144,
                    maxWidth: 176,
                    popoverMinWidth: 264,
                    accessibilityLabel: "When to play the sound for \(eventDesc.label)"
                )
                .disabled(muted)

                ScreenLookTactileButton(
                    symbol: "play.fill",
                    variant: .secondary,
                    tooltip: "Play the sound for \(eventDesc.label.lowercased())",
                    accessibilityLabelText: "Play the sound for \(eventDesc.label)"
                ) {
                    _ = engine.preview(event)
                }
                .disabled(engine.packID == SoundFeedbackEngine.silentPackID && !hasCustomFile)

                ScreenLookTactileButton(
                    title: "Choose file",
                    variant: .secondary,
                    tooltip: "Choose a sound file for \(eventDesc.label.lowercased())"
                ) {
                    chooseCustomAudioFile(for: eventDesc)
                }

                if hasOverride {
                    ScreenLookTactileButton(
                        title: "Reset",
                        variant: .secondary,
                        tooltip: "Use the usual sound for \(eventDesc.label.lowercased()) again"
                    ) {
                        engine.resetEvent(event)
                    }
                }
            }
        }
        .opacity(muted ? 0.56 : 1.0)
    }

    private func chooseCustomAudioFile(for eventDesc: SoundCueEventDescriptor) {
        let panel = NSOpenPanel()
        panel.title = "Choose a sound for \(eventDesc.label)"
        panel.prompt = "Choose a sound"
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        panel.allowedContentTypes = [
            .wav,
            .mp3,
            .aiff,
            .mpeg4Audio,
            UTType(filenameExtension: "caf") ?? .audio,
        ]
        if panel.runModal() == .OK, let url = panel.url {
            engine.setCustomFile(url, for: eventDesc.eventID)
            _ = engine.preview(eventDesc.eventID)
        }
    }

    private func pickAudioFile(completion: @escaping (String) -> Void) {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [.audio]
        if panel.runModal() == .OK, let path = panel.url?.path {
            completion(path)
        }
    }
}

// MARK: - Settings Section 3: Tool Rules

struct ToolRulesSettingsSection: View {
    @ObservedWhileSeen var store: ToolRulesStore

    @ViewState private var showingAddRule = false
    @ViewState private var ruleActorDraft = "*"
    @ViewState private var ruleToolDraft = ""
    @ViewState private var ruleLabelDraft = ""
    @ViewState private var ruleDecisionDraft = ToolGateRuleItem.decisionAsk

    private let decisionOptions: [(String, String)] = [
        (ToolGateRuleItem.decisionAuto, "Allow"),
        (ToolGateRuleItem.decisionAsk, "Ask"),
        (ToolGateRuleItem.decisionOff, "Off"),
    ]

    var body: some View {
        VStack(alignment: .leading, spacing: SettingsMetrics.sectionSpacing) {
            SettingsSection(title: "What your AIs can do") {
                ForEach(store.rules) { rule in
                    SettingsRow(
                        title: rule.label,
                        subtitle: rule.actor_scope == "*"
                            ? "\(ScreenLookLabels.toolCategory(rule.tool_id)) · All AIs"
                            : "\(ScreenLookLabels.toolCategory(rule.tool_id)) · \(rule.actor_scope)"
                    ) {
                        HStack(spacing: ScreenLookMetrics.actionClusterSpacing) {
                            ScreenLookSegmentedControl(
                                selection: Binding(
                                    get: { rule.decision },
                                    set: { store.setDecision(ruleID: rule.id, decision: $0) }
                                ),
                                options: decisionOptions,
                                accessibilityLabel: "May they: \(rule.label)"
                            )
                            .frame(width: 180)

                            ScreenLookTactileButton(
                                symbol: "trash",
                                variant: .destructive,
                                tooltip: "Remove this rule",
                                accessibilityLabelText: "Remove \(rule.label)"
                            ) {
                                store.removeRule(id: rule.id)
                            }
                        }
                    }
                }

                if showingAddRule {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack(spacing: 8) {
                            ScreenLookTextField(placeholder: "Name of the AI (* is all of them)", text: $ruleActorDraft)
                                .frame(width: 120)
                            ScreenLookTextField(placeholder: "App (e.g. Terminal)", text: $ruleToolDraft)
                            ScreenLookTextField(placeholder: "What it's about", text: $ruleLabelDraft)
                        }
                        HStack(spacing: 8) {
                            ScreenLookSegmentedControl(
                                selection: $ruleDecisionDraft,
                                options: decisionOptions,
                                accessibilityLabel: "What the new rule says"
                            )
                            .frame(width: 180)
                            Spacer()
                            ScreenLookTactileButton(title: "Cancel", variant: .secondary) {
                                showingAddRule = false
                            }
                            ScreenLookTactileButton(title: "Add", variant: .primary) {
                                store.addRule(
                                    actorScope: ruleActorDraft,
                                    toolID: ruleToolDraft,
                                    label: ruleLabelDraft,
                                    decision: ruleDecisionDraft
                                )
                                ruleToolDraft = ""
                                ruleLabelDraft = ""
                                showingAddRule = false
                            }
                            .disabledWhen(ruleToolDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        }
                    }
                    .padding(.horizontal, ScreenLookMetrics.rowHorizontalPadding)
                    .padding(.vertical, 10)
                } else {
                    SettingsRow(
                        title: "Your own rule"
                    ) {
                        ScreenLookTactileButton(
                            title: "Add rule",
                            symbol: "plus",
                            variant: .secondary,
                            tooltip: "Add a rule for an app"
                        ) {
                            ruleActorDraft = "*"
                            ruleToolDraft = ""
                            ruleLabelDraft = ""
                            ruleDecisionDraft = ToolGateRuleItem.decisionAsk
                            withAnimation(Theme.Motion.snappy) { showingAddRule = true }
                        }
                    }
                }
            }
        }
    }
}
