import AppKit
import SwiftUI
import XdiveClient
import XdiveCore

// MARK: - Subtle Party Presence Pill (`Open / Knock / Lock`, Zero-Clutter, Zero-Truncation)

struct PartyPresencePill: View {
    @ObservedObject var controller: PartyPresenceController
    var compactIconOnly: Bool = false

    @ViewState private var pickerPresented = false
    @ViewState private var hovered = false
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
        Button {
            pickerPresented.toggle()
        } label: {
            Group {
                if compactIconOnly {
                    Image(systemName: descriptor.symbol)
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(hovered || pickerPresented ? P.ink : tintColor)
                        .frame(width: 24, height: 24)
                        .background(
                            RoundedRectangle(cornerRadius: Theme.Radius.chip, style: .continuous)
                                .fill(hovered || pickerPresented ? P.glassHover : Color.clear)
                        )
                        .contentShape(RoundedRectangle(cornerRadius: Theme.Radius.chip, style: .continuous))
                } else {
                    HStack(spacing: 3.5) {
                        Image(systemName: descriptor.symbol)
                            .font(.system(size: 9.5, weight: .semibold))
                            .foregroundStyle(tintColor)
                        Text(descriptor.plainLabel)
                            .font(.system(size: 10.5, weight: .medium))
                            .foregroundStyle(hovered ? P.ink : P.ink2)
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                    }
                    .padding(.horizontal, 7)
                    .frame(height: 22)
                    .background(
                        RoundedRectangle(cornerRadius: Theme.Radius.chip, style: .continuous)
                            .fill(hovered || pickerPresented ? P.glassHover : P.glassWell)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: Theme.Radius.chip, style: .continuous)
                            .strokeBorder(P.glassBorder, lineWidth: 0.5)
                    )
                    .contentShape(RoundedRectangle(cornerRadius: Theme.Radius.chip, style: .continuous))
                }
            }
        }
        .buttonStyle(TactilePressStyle())
        .fixedSize(horizontal: true, vertical: false)
        .onHover { hovered = $0 }
        .popover(isPresented: $pickerPresented, arrowEdge: .bottom) {
            partyPickerPopover
        }
        .xdiveTooltip("Screen access: \(descriptor.plainLabel) — \(descriptor.summary)", visibleTriggerLabel: compactIconOnly ? nil : descriptor.plainLabel)
        .accessibilityLabel("Screen access: \(descriptor.plainLabel)")
    }

    private var partyPickerPopover: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Screen access")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(P.ink3)
                .padding(.horizontal, 8)
                .padding(.top, 2)

            ForEach(controller.availableModes) { item in
                let selected = controller.mode == item.id
                Button {
                    pickerPresented = false
                    Task { await controller.setMode(item.id) }
                } label: {
                    HStack(alignment: .top, spacing: 8) {
                        Image(systemName: item.symbol)
                            .font(.system(size: 11.5, weight: .semibold))
                            .foregroundStyle(selected ? P.canopy : P.ink2)
                            .frame(width: 16)
                            .padding(.top, 2)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(item.plainLabel)
                                .font(.system(size: 12.5, weight: selected ? .semibold : .medium))
                                .foregroundStyle(P.ink)
                            if !item.summary.isEmpty {
                                Text(item.summary)
                                    .font(.system(size: 10.5))
                                    .foregroundStyle(P.ink3)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                        Spacer(minLength: 6)
                        if selected {
                            Image(systemName: "checkmark")
                                .font(.system(size: 10.5, weight: .semibold))
                                .foregroundStyle(P.canopy)
                                .padding(.top, 2)
                        }
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 6)
                    .background(
                        RoundedRectangle(cornerRadius: ScreenLookMetrics.cornerRadius, style: .continuous)
                            .fill(selected ? P.glassWell : Color.clear)
                    )
                    .contentShape(RoundedRectangle(cornerRadius: ScreenLookMetrics.cornerRadius, style: .continuous))
                }
                .buttonStyle(.plain)
            }
        }
        .padding(8)
        .frame(width: 248)
    }
}

// MARK: - Settings Section 1: Profile Triggers (Right-Aligned Controls via Shared Screen Look Primitives)

struct ProfileTriggersSettingsSection: View {
    @ObservedObject var store: ProfileTriggersStore

    @ViewState private var showingAddForm = false
    @ViewState private var editingID: String? = nil
    @ViewState private var draftLabel = ""
    @ViewState private var draftModality = "voice_phrase"
    @ViewState private var draftKey = ""
    @ViewState private var draftOperation = ""

    private let suggestedModalities = ["voice_phrase", "silent_speech", "hand_gesture", "hotkey", "sound"]

    var body: some View {
        SettingsSection(title: "Triggers") {
            ForEach(store.bindings) { item in
                if editingID == item.id {
                    triggerEditorRow(isNew: false, itemID: item.id)
                } else {
                    ScreenLookSettingsRow(
                        title: item.label,
                        subtitle: "\(ScreenLookLabels.triggerModality(item.modality)) · \"\(item.match_key)\" → \(ScreenLookLabels.triggerOperation(item.operation))"
                    ) {
                        HStack(spacing: ScreenLookMetrics.actionClusterSpacing) {
                            ScreenLookTactileButton(
                                title: "Edit",
                                variant: .secondary,
                                tooltip: "Edit trigger binding"
                            ) {
                                editingID = item.id
                                draftLabel = item.label
                                draftModality = item.modality
                                draftKey = item.match_key
                                draftOperation = item.operation
                                showingAddForm = false
                            }

                            if item.custom {
                                ScreenLookTactileButton(
                                    symbol: "trash",
                                    variant: .destructive,
                                    tooltip: "Remove custom trigger",
                                    accessibilityLabelText: "Remove \(item.label)"
                                ) {
                                    store.remove(id: item.id)
                                }
                            }

                            ScreenLookSwitchButton(
                                isOn: Binding(
                                    get: { item.enabled },
                                    set: { store.setEnabled(item.id, enabled: $0) }
                                ),
                                accessibilityLabel: "Enable \(item.label)"
                            )
                        }
                    }
                }
            }

            if showingAddForm {
                triggerEditorRow(isNew: true, itemID: nil)
            } else {
                ScreenLookSettingsRow(
                    title: "Custom trigger",
                    subtitle: "Bind any phrase, gesture, sound, or hotkey to any operation"
                ) {
                    ScreenLookTactileButton(
                        title: "+ Add trigger",
                        variant: .secondary,
                        tooltip: "Add a new custom trigger binding"
                    ) {
                        editingID = nil
                        draftLabel = ""
                        draftModality = "voice_phrase"
                        draftKey = ""
                        draftOperation = ""
                        withAnimation(Theme.Motion.snappy) {
                            showingAddForm = true
                        }
                    }
                }
            }
        }
    }

    private func triggerEditorRow(isNew: Bool, itemID: String?) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                ScreenLookTextField(placeholder: "Name (e.g. Float bar)", text: $draftLabel)
                ScreenLookTextField(placeholder: "Modality (e.g. voice_phrase)", text: $draftModality)
                    .frame(width: 156)
            }
            HStack(spacing: 8) {
                ScreenLookTextField(placeholder: "When (e.g. undock)", text: $draftKey)
                ScreenLookTextField(placeholder: "Run operation (e.g. undock)", text: $draftOperation)
            }
            HStack(spacing: 6) {
                ForEach(suggestedModalities, id: \.self) { mod in
                    Button(mod.replacingOccurrences(of: "_", with: " ")) {
                        draftModality = mod
                    }
                    .buttonStyle(LinkButton(color: draftModality == mod ? P.canopy : P.ink3))
                }
                Spacer()
                ScreenLookTactileButton(title: "Cancel", variant: .secondary) {
                    showingAddForm = false
                    editingID = nil
                }
                ScreenLookTactileButton(title: isNew ? "Add" : "Save", variant: .primary) {
                    if isNew {
                        store.add(label: draftLabel, modality: draftModality, matchKey: draftKey, operation: draftOperation)
                        showingAddForm = false
                    } else if let itemID, var existing = store.bindings.first(where: { $0.id == itemID }) {
                        existing.label = draftLabel.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? existing.label : draftLabel
                        existing.modality = draftModality.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? existing.modality : draftModality
                        existing.match_key = draftKey.trimmingCharacters(in: .whitespacesAndNewlines)
                        existing.operation = draftOperation.trimmingCharacters(in: .whitespacesAndNewlines)
                        store.update(existing)
                        editingID = nil
                    }
                }
                .disabled(draftKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || draftOperation.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(.horizontal, ScreenLookMetrics.rowHorizontalPadding)
        .padding(.vertical, 10)
    }
}

// MARK: - Settings Section 2: Chimes & Schedules (Preview Playback, Sound Library & Generator, Aligned Controls)

struct ChimesAndSchedulesSettingsSection: View {
    @ObservedObject var store: ChimesAndSchedulesStore

    @ViewState private var presets: [ChimePresetDescriptor] = ChimeAudioCatalog.loadPresets()
    @ViewState private var generators: [SoundGeneratorDescriptor] = ChimeAudioCatalog.loadGenerators()
    @ViewState private var localSoundFiles: [DiscoveredSoundFile] = ChimeAudioCatalog.discoverLocalSoundFiles()
    @ViewState private var previewingRuleID: String? = nil
    @ViewState private var soundPickerRuleID: String? = nil
    @ViewState private var generatorPromptDraft = ""
    @ViewState private var selectedGeneratorID = "diffusers-audio"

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
        ("preconfigured", "Chime"),
        ("custom_file", "File"),
        ("silent", "Silent"),
    ]

    private func displayAssetLabel(for rule: ChimeRuleItem) -> String {
        if rule.sound_mode == "silent" { return "Silent" }
        if rule.sound_asset.hasPrefix("generate:") {
            return "Generated SFX"
        }
        let canonical = ChimeAudioCatalog.canonicalPresetID(for: rule.sound_asset)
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
        _ = ChimeAudioPreviewPlayer.shared.preview(rule: rule, presets: presets)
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
        VStack(alignment: .leading, spacing: SettingsMetrics.sectionSpacing) {
            SettingsSection(title: "Chimes") {
                ForEach(store.chimes) { rule in
                    let isSilent = rule.sound_mode == "silent"
                    let isPlaying = previewingRuleID == rule.id
                    let scopeLabel = rule.actor_scope == "*" ? "All actors" : rule.actor_scope
                    let assetLabel = displayAssetLabel(for: rule)

                    ScreenLookSettingsRow(
                        title: ScreenLookLabels.chimeEvent(rule.event_kind),
                        subtitle: "\(scopeLabel) · \(assetLabel)"
                    ) {
                        HStack(spacing: ScreenLookMetrics.actionClusterSpacing) {
                            ScreenLookTactileButton(
                                symbol: isPlaying ? "speaker.wave.2.fill" : "play.fill",
                                variant: .subtle,
                                isActive: isPlaying,
                                tooltip: isSilent ? "Muted — switch to Chime or File to preview" : "Play \(assetLabel)",
                                accessibilityLabelText: "Preview \(rule.event_kind) chime"
                            ) {
                                previewChime(rule)
                            }
                            .disabled(isSilent)

                            SettingsSegmentedControl(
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
                                accessibilityLabel: "Chime mode for \(rule.event_kind)"
                            )
                            .frame(width: 168)

                            if !isSilent {
                                ScreenLookTactileButton(
                                    symbol: rule.sound_mode == "custom_file" ? "folder" : "music.note.list",
                                    variant: .secondary,
                                    isActive: soundPickerRuleID == rule.id,
                                    tooltip: "Choose chime, local sound file, or generate sound effect",
                                    accessibilityLabelText: "Choose sound for \(rule.event_kind)"
                                ) {
                                    localSoundFiles = ChimeAudioCatalog.discoverLocalSoundFiles()
                                    generatorPromptDraft = ""
                                    soundPickerRuleID = (soundPickerRuleID == rule.id) ? nil : rule.id
                                }
                                .popover(
                                    isPresented: Binding(
                                        get: { soundPickerRuleID == rule.id },
                                        set: { if !$0 && soundPickerRuleID == rule.id { soundPickerRuleID = nil } }
                                    ),
                                    arrowEdge: .bottom
                                ) {
                                    soundLibraryPopover(for: rule)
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
                                accessibilityLabel: "Enable \(rule.event_kind) chime"
                            )
                        }
                    }
                }

                if showingAddChime {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack(spacing: 8) {
                            ScreenLookTextField(placeholder: "Event (e.g. build_failed)", text: $chimeEventDraft)
                            ScreenLookTextField(placeholder: "Actor scope (* = all)", text: $chimeScopeDraft)
                                .frame(width: 136)
                        }
                        HStack(spacing: 8) {
                            ScreenLookDropdown(
                                selection: $chimeAssetDraft,
                                options: presets.map {
                                    ScreenLookDropdownOption(value: $0.id, label: $0.label, subtitle: $0.description, symbol: "bell")
                                },
                                placeholder: "Select chime",
                                minWidth: 160,
                                maxWidth: 220,
                                accessibilityLabel: "Chime preset"
                            )
                            ScreenLookTactileButton(title: "File…", symbol: "folder", variant: .secondary, tooltip: "Pick a local audio file") {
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
                            .disabled(chimeEventDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        }
                    }
                    .padding(.horizontal, ScreenLookMetrics.rowHorizontalPadding)
                    .padding(.vertical, 10)
                } else {
                    ScreenLookSettingsRow(
                        title: "Custom event chime",
                        subtitle: "Play a chime, local file from ~/.xdive/sounds, or generated sound effect"
                    ) {
                        ScreenLookTactileButton(
                            title: "+ Add chime",
                            variant: .secondary,
                            tooltip: "Add a new event chime rule"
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

            SettingsSection(title: "Quiet schedules") {
                ForEach(store.schedules) { sched in
                    ScreenLookSettingsRow(
                        title: sched.label,
                        subtitle: "\(sched.start_hhmm)–\(sched.end_hhmm) · \(ScreenLookLabels.scheduleDays(sched.days)) · \(ScreenLookLabels.schedulePosture(sched.posture))"
                    ) {
                        HStack(spacing: ScreenLookMetrics.actionClusterSpacing) {
                            ScreenLookTactileButton(
                                symbol: "trash",
                                variant: .destructive,
                                tooltip: "Remove schedule window",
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
                                accessibilityLabel: "Enable \(sched.label)"
                            )
                        }
                    }
                }

                if showingAddSchedule {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack(spacing: 8) {
                            ScreenLookTextField(placeholder: "Window name (e.g. Out of office)", text: $schedLabelDraft)
                            ScreenLookTextField(placeholder: "Posture (dnd / lock)", text: $schedPostureDraft)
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
                            .disabled(schedLabelDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        }
                    }
                    .padding(.horizontal, ScreenLookMetrics.rowHorizontalPadding)
                    .padding(.vertical, 10)
                } else {
                    ScreenLookSettingsRow(
                        title: "Do Not Disturb & Out of Office",
                        subtitle: "Automatically mute chimes and route drops to inbox"
                    ) {
                        ScreenLookTactileButton(
                            title: "+ Add schedule",
                            variant: .secondary,
                            tooltip: "Add a quiet hours or out-of-office schedule"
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
    }

    private func soundLibraryPopover(for rule: ChimeRuleItem) -> some View {
        let canonical = ChimeAudioCatalog.canonicalPresetID(for: rule.sound_asset)
        return VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Sound library")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(P.ink)
                Spacer()
                ScreenLookTactileButton(title: "Browse file…", symbol: "folder", variant: .secondary, height: 24) {
                    soundPickerRuleID = nil
                    pickAudioFile { path in
                        var updated = rule
                        updated.sound_mode = "custom_file"
                        updated.sound_asset = path
                        store.updateChime(updated)
                        previewChime(updated)
                    }
                }
            }

            ScrollView(.vertical, showsIndicators: true) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Built-in chimes")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(P.ink3)
                        .padding(.horizontal, 6)

                    ForEach(presets) { preset in
                        let selected = rule.sound_mode == "preconfigured" && canonical == preset.id
                        HStack(spacing: 6) {
                            Button {
                                var updated = rule
                                updated.sound_mode = "preconfigured"
                                updated.sound_asset = preset.id
                                store.updateChime(updated)
                                previewChime(updated)
                            } label: {
                                HStack(spacing: 8) {
                                    VStack(alignment: .leading, spacing: 1) {
                                        Text(preset.label)
                                            .font(.system(size: 12, weight: selected ? .semibold : .medium))
                                            .foregroundStyle(P.ink)
                                        if !preset.description.isEmpty {
                                            Text(preset.description)
                                                .font(.system(size: 10))
                                                .foregroundStyle(P.ink3)
                                                .lineLimit(1)
                                        }
                                    }
                                    Spacer(minLength: 6)
                                    if selected {
                                        Image(systemName: "checkmark")
                                            .font(.system(size: 10, weight: .semibold))
                                            .foregroundStyle(P.canopy)
                                    }
                                }
                                .padding(.horizontal, 8)
                                .padding(.vertical, 5)
                                .background(
                                    RoundedRectangle(cornerRadius: ScreenLookMetrics.nestedCornerRadius, style: .continuous)
                                        .fill(selected ? P.glassWell : Color.clear)
                                )
                                .contentShape(RoundedRectangle(cornerRadius: ScreenLookMetrics.nestedCornerRadius, style: .continuous))
                            }
                            .buttonStyle(.plain)

                            ScreenLookTactileButton(symbol: "play.fill", variant: .subtle, height: 24, accessibilityLabelText: "Preview \(preset.label)") {
                                _ = ChimeAudioPreviewPlayer.shared.playProceduralPreset(preset)
                            }
                        }
                    }

                    if !localSoundFiles.isEmpty {
                        Text("Local audio files")
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundStyle(P.ink3)
                            .padding(.horizontal, 6)
                            .padding(.top, 6)

                        ForEach(localSoundFiles.prefix(8)) { file in
                            let selected = rule.sound_mode == "custom_file" && rule.sound_asset == file.path
                            HStack(spacing: 6) {
                                Button {
                                    var updated = rule
                                    updated.sound_mode = "custom_file"
                                    updated.sound_asset = file.path
                                    store.updateChime(updated)
                                    _ = ChimeAudioPreviewPlayer.shared.playFile(atPath: file.path)
                                } label: {
                                    HStack(spacing: 6) {
                                        Image(systemName: "waveform")
                                            .font(.system(size: 10.5))
                                            .foregroundStyle(P.ink2)
                                        VStack(alignment: .leading, spacing: 1) {
                                            Text(file.name)
                                                .font(.system(size: 12, weight: selected ? .semibold : .medium))
                                                .foregroundStyle(P.ink)
                                                .lineLimit(1)
                                            Text(file.source)
                                                .font(.system(size: 10))
                                                .foregroundStyle(P.ink3)
                                        }
                                        Spacer()
                                        if selected {
                                            Image(systemName: "checkmark")
                                                .font(.system(size: 10, weight: .semibold))
                                                .foregroundStyle(P.canopy)
                                        }
                                    }
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 5)
                                    .background(
                                        RoundedRectangle(cornerRadius: ScreenLookMetrics.nestedCornerRadius, style: .continuous)
                                            .fill(selected ? P.glassWell : Color.clear)
                                    )
                                }
                                .buttonStyle(.plain)

                                ScreenLookTactileButton(symbol: "play.fill", variant: .subtle, height: 24, accessibilityLabelText: "Preview \(file.name)") {
                                    _ = ChimeAudioPreviewPlayer.shared.playFile(atPath: file.path)
                                }
                            }
                        }
                    }
                }
            }
            .frame(maxHeight: 210)

            Rectangle()
                .fill(P.hairline)
                .frame(height: 0.5)

            VStack(alignment: .leading, spacing: 6) {
                Text("Generate sound effect")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(P.ink3)
                HStack(spacing: 6) {
                    ScreenLookTextField(
                        placeholder: "Describe a sound (e.g. crisp bamboo tap)",
                        text: $generatorPromptDraft,
                        height: 28
                    )
                    ScreenLookTactileButton(title: "Bind", symbol: "sparkles", variant: .primary, height: 28) {
                        let prompt = generatorPromptDraft.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard !prompt.isEmpty else { return }
                        let encoded = prompt.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? prompt
                        let engine = generators.first(where: { $0.id == selectedGeneratorID })?.id ?? "diffusers-audio"
                        var updated = rule
                        updated.sound_mode = "preconfigured"
                        updated.sound_asset = "generate:\(engine)?prompt=\(encoded)"
                        store.updateChime(updated)
                        soundPickerRuleID = nil
                    }
                    .disabled(generatorPromptDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
        .padding(12)
        .frame(width: 312)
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

// MARK: - Settings Section 3: Tool Permissions (Auto-Approve Rules) & Clarified Spend Caps

struct PermissionsAndSpendSettingsSection: View {
    @ObservedObject var store: PermissionsAndSpendStore

    @ViewState private var showingAddRule = false
    @ViewState private var ruleActorDraft = "*"
    @ViewState private var ruleToolDraft = ""
    @ViewState private var ruleLabelDraft = ""
    @ViewState private var ruleDecisionDraft = ToolGateRuleItem.decisionAsk

    private let decisionOptions: [(String, String)] = [
        (ToolGateRuleItem.decisionAuto, "Auto"),
        (ToolGateRuleItem.decisionAsk, "Ask"),
        (ToolGateRuleItem.decisionOff, "Off"),
    ]

    private var autoApproveCount: Int {
        store.rules.filter { $0.decision == ToolGateRuleItem.decisionAuto }.count
    }

    private var askCount: Int {
        store.rules.filter { $0.decision == ToolGateRuleItem.decisionAsk }.count
    }

    private var offCount: Int {
        store.rules.filter { $0.decision == ToolGateRuleItem.decisionOff }.count
    }

    private var allReadOnlyAutoApproved: Bool {
        store.rules
            .filter { $0.tool_id == "files_read" || $0.tool_id == "screen_drop" }
            .allSatisfy { $0.decision == ToolGateRuleItem.decisionAuto }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: SettingsMetrics.sectionSpacing) {
            SettingsSection(title: "Auto-approve & tool rules") {
                ScreenLookSettingsRow(
                    title: "Auto-approve safe read-only actions",
                    subtitle: "\(autoApproveCount) auto · \(askCount) ask first · \(offCount) off"
                ) {
                    ScreenLookSwitchButton(
                        isOn: Binding(
                            get: { allReadOnlyAutoApproved },
                            set: { on in
                                let decision = on ? ToolGateRuleItem.decisionAuto : ToolGateRuleItem.decisionAsk
                                for rule in store.rules where rule.tool_id == "files_read" || rule.tool_id == "screen_drop" {
                                    store.setDecision(ruleID: rule.id, decision: decision)
                                }
                            }
                        ),
                        accessibilityLabel: "Auto-approve safe read-only actions"
                    )
                }

                ForEach(store.rules) { rule in
                    ScreenLookSettingsRow(
                        title: rule.label,
                        subtitle: rule.actor_scope == "*"
                            ? "\(ScreenLookLabels.toolCategory(rule.tool_id)) · All actors"
                            : "\(ScreenLookLabels.toolCategory(rule.tool_id)) · \(rule.actor_scope)"
                    ) {
                        HStack(spacing: ScreenLookMetrics.actionClusterSpacing) {
                            SettingsSegmentedControl(
                                selection: Binding(
                                    get: { rule.decision },
                                    set: { store.setDecision(ruleID: rule.id, decision: $0) }
                                ),
                                options: decisionOptions,
                                accessibilityLabel: "\(rule.label) permission"
                            )
                            .frame(width: 180)

                            ScreenLookTactileButton(
                                symbol: "trash",
                                variant: .destructive,
                                tooltip: "Remove permission rule",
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
                            ScreenLookTextField(placeholder: "Actor (* = all)", text: $ruleActorDraft)
                                .frame(width: 120)
                            ScreenLookTextField(placeholder: "Tool ID (e.g. git_push)", text: $ruleToolDraft)
                            ScreenLookTextField(placeholder: "Label", text: $ruleLabelDraft)
                        }
                        HStack(spacing: 8) {
                            SettingsSegmentedControl(
                                selection: $ruleDecisionDraft,
                                options: decisionOptions,
                                accessibilityLabel: "Default permission for new rule"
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
                            .disabled(ruleToolDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        }
                    }
                    .padding(.horizontal, ScreenLookMetrics.rowHorizontalPadding)
                    .padding(.vertical, 10)
                } else {
                    ScreenLookSettingsRow(
                        title: "Custom rule",
                        subtitle: "Set Auto, Ask, or Off for any actor and tool"
                    ) {
                        ScreenLookTactileButton(
                            title: "+ Add rule",
                            variant: .secondary,
                            tooltip: "Add a custom 3-state permission rule"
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

            SettingsSection(title: "Spend caps") {
                ScreenLookSettingsRow(
                    title: "Pause before spending",
                    subtitle: "Pause before an AI spends your money on paid API calls or web purchases"
                ) {
                    ScreenLookSwitchButton(
                        isOn: Binding(
                            get: { store.spendCaps.enabled },
                            set: { store.setSpendCapsEnabled($0) }
                        ),
                        accessibilityLabel: "Enable spend caps"
                    )
                }

                spendRow(
                    title: "Daily limit",
                    subtitle: "Resets every day",
                    value: store.spendCaps.daily_usd
                ) { next in
                    store.updateSpendCaps(daily: next, weekly: store.spendCaps.weekly_usd, monthly: store.spendCaps.monthly_usd)
                }
                spendRow(
                    title: "Weekly limit",
                    subtitle: "Resets every Monday",
                    value: store.spendCaps.weekly_usd
                ) { next in
                    store.updateSpendCaps(daily: store.spendCaps.daily_usd, weekly: next, monthly: store.spendCaps.monthly_usd)
                }
                spendRow(
                    title: "Monthly limit",
                    subtitle: "Resets on the 1st of each month",
                    value: store.spendCaps.monthly_usd
                ) { next in
                    store.updateSpendCaps(daily: store.spendCaps.daily_usd, weekly: store.spendCaps.weekly_usd, monthly: next)
                }
            }
        }
    }

    private func spendRow(title: String, subtitle: String, value: Double, onCommit: @escaping (Double) -> Void) -> some View {
        ScreenLookSettingsRow(title: title, subtitle: subtitle) {
            ScreenLookNumericField(
                title: title,
                value: Binding(
                    get: { value },
                    set: { onCommit(max(0, $0)) }
                ),
                prefix: "$",
                suffix: store.spendCaps.currency,
                fieldWidth: 72,
                accessibilityLabel: title
            )
            .disabled(!store.spendCaps.enabled)
        }
        .opacity(store.spendCaps.enabled ? 1.0 : 0.55)
    }
}
