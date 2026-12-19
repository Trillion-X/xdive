import AppKit
import SwiftUI
import XdiveClient
import XdiveCore

// MARK: - Subtle Party Presence Pill (`Open / Knock / Lock`, Zero-Clutter)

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
            HStack(spacing: 4) {
                Image(systemName: descriptor.symbol)
                    .font(.system(size: 9.5, weight: .semibold))
                    .foregroundStyle(tintColor)
                if !compactIconOnly {
                    Text(descriptor.label)
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(hovered ? P.ink : P.ink2)
                        .lineLimit(1)
                }
            }
            .padding(.horizontal, compactIconOnly ? 5 : 7)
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
        .buttonStyle(TactilePressStyle())
        .onHover { hovered = $0 }
        .popover(isPresented: $pickerPresented, arrowEdge: .bottom) {
            partyPickerPopover
        }
        .xdiveTooltip("Party presence: \(descriptor.label) — \(descriptor.summary)", visibleTriggerLabel: compactIconOnly ? nil : descriptor.label)
        .accessibilityLabel("Party presence: \(descriptor.label)")
    }

    private var partyPickerPopover: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Party presence")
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
                            Text(item.label)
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
                        RoundedRectangle(cornerRadius: Theme.Radius.chip, style: .continuous)
                            .fill(selected ? P.glassWell : Color.clear)
                    )
                    .contentShape(RoundedRectangle(cornerRadius: Theme.Radius.chip, style: .continuous))
                }
                .buttonStyle(.plain)
            }
        }
        .padding(8)
        .frame(width: 248)
    }
}

// MARK: - Settings Section 1: Profile Triggers (Infinite Open Trigger -> Operation Bindings)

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
                    SettingsRow(
                        title: item.label,
                        subtitle: "\(item.modality.replacingOccurrences(of: "_", with: " ")) · \"\(item.match_key)\" → \(item.operation)"
                    ) {
                        HStack(spacing: 8) {
                            Button("Edit") {
                                editingID = item.id
                                draftLabel = item.label
                                draftModality = item.modality
                                draftKey = item.match_key
                                draftOperation = item.operation
                                showingAddForm = false
                            }
                            .buttonStyle(SecondaryButton())
                            .xdiveTooltip("Edit trigger binding", visibleTriggerLabel: "Edit")

                            if item.custom {
                                Button {
                                    store.remove(id: item.id)
                                } label: {
                                    Image(systemName: "trash")
                                        .font(.system(size: 11, weight: .medium))
                                }
                                .buttonStyle(SecondaryButton())
                                .xdiveTooltip("Remove custom trigger")
                                .accessibilityLabel("Remove \(item.label)")
                            }

                            Toggle("", isOn: Binding(
                                get: { item.enabled },
                                set: { store.setEnabled(item.id, enabled: $0) }
                            ))
                            .labelsHidden()
                            .accessibilityLabel("Enable \(item.label)")
                        }
                    }
                }
            }

            if showingAddForm {
                triggerEditorRow(isNew: true, itemID: nil)
            } else {
                SettingsRow(title: "Custom trigger", subtitle: "Bind any phrase, gesture, sound, or hotkey to any operation") {
                    Button("+ Add trigger") {
                        editingID = nil
                        draftLabel = ""
                        draftModality = "voice_phrase"
                        draftKey = ""
                        draftOperation = ""
                        withAnimation(Theme.Motion.snappy) {
                            showingAddForm = true
                        }
                    }
                    .buttonStyle(SecondaryButton())
                    .xdiveTooltip("Add a new custom trigger binding", visibleTriggerLabel: "+ Add trigger")
                }
            }
        }
    }

    private func triggerEditorRow(isNew: Bool, itemID: String?) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                TextField("Name (e.g. Float bar)", text: $draftLabel)
                    .textFieldStyle(.roundedBorder)
                TextField("Modality (e.g. voice_phrase)", text: $draftModality)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 148)
            }
            HStack(spacing: 8) {
                TextField("When (e.g. undock)", text: $draftKey)
                    .textFieldStyle(.roundedBorder)
                TextField("Run operation (e.g. undock)", text: $draftOperation)
                    .textFieldStyle(.roundedBorder)
            }
            HStack(spacing: 6) {
                ForEach(suggestedModalities, id: \.self) { mod in
                    Button(mod.replacingOccurrences(of: "_", with: " ")) {
                        draftModality = mod
                    }
                    .buttonStyle(LinkButton(color: draftModality == mod ? P.canopy : P.ink3))
                }
                Spacer()
                Button("Cancel") {
                    showingAddForm = false
                    editingID = nil
                }
                .buttonStyle(SecondaryButton())
                Button(isNew ? "Add" : "Save") {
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
                .buttonStyle(PrimaryButton())
                .disabled(draftKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || draftOperation.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(.horizontal, SettingsMetrics.rowHorizontalPadding)
        .padding(.vertical, 10)
    }
}

// MARK: - Settings Section 2: Chimes & Schedules (N×N Event Chimes + Infinite DND / Out-of-Office Windows)

struct ChimesAndSchedulesSettingsSection: View {
    @ObservedObject var store: ChimesAndSchedulesStore

    @ViewState private var showingAddChime = false
    @ViewState private var chimeEventDraft = ""
    @ViewState private var chimeScopeDraft = "*"
    @ViewState private var chimeModeDraft = "preconfigured"
    @ViewState private var chimeAssetDraft = "glass_soft"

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

    var body: some View {
        VStack(alignment: .leading, spacing: SettingsMetrics.sectionSpacing) {
            SettingsSection(title: "Chimes") {
                ForEach(store.chimes) { rule in
                    SettingsRow(
                        title: rule.event_kind.replacingOccurrences(of: "_", with: " ").capitalized,
                        subtitle: rule.actor_scope == "*" ? "All actors · \(rule.sound_asset.isEmpty ? rule.sound_mode : rule.sound_asset)" : "\(rule.actor_scope) · \(rule.sound_asset.isEmpty ? rule.sound_mode : rule.sound_asset)"
                    ) {
                        HStack(spacing: 8) {
                            SettingsSegmentedControl(
                                selection: Binding(
                                    get: { rule.sound_mode },
                                    set: { nextMode in
                                        var updated = rule
                                        updated.sound_mode = nextMode
                                        if nextMode == "silent" { updated.sound_asset = "" }
                                        store.updateChime(updated)
                                    }
                                ),
                                options: soundModeOptions,
                                accessibilityLabel: "Chime mode for \(rule.event_kind)"
                            )
                            .frame(width: 174)

                            if rule.sound_mode == "custom_file" {
                                Button("Pick…") {
                                    pickAudioFile { path in
                                        var updated = rule
                                        updated.sound_asset = path
                                        store.updateChime(updated)
                                    }
                                }
                                .buttonStyle(SecondaryButton())
                                .xdiveTooltip("Choose a custom WAV, MP3, or AIFF chime file", visibleTriggerLabel: "Pick…")
                            }

                            Toggle("", isOn: Binding(
                                get: { rule.enabled },
                                set: { on in
                                    var updated = rule
                                    updated.enabled = on
                                    store.updateChime(updated)
                                }
                            ))
                            .labelsHidden()
                        }
                    }
                }

                if showingAddChime {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack(spacing: 8) {
                            TextField("Event (e.g. build_failed)", text: $chimeEventDraft)
                                .textFieldStyle(.roundedBorder)
                            TextField("Actor scope (* = all)", text: $chimeScopeDraft)
                                .textFieldStyle(.roundedBorder)
                                .frame(width: 130)
                        }
                        HStack(spacing: 8) {
                            TextField("Sound preset or file path", text: $chimeAssetDraft)
                                .textFieldStyle(.roundedBorder)
                            Button("File…") {
                                pickAudioFile { path in
                                    chimeModeDraft = "custom_file"
                                    chimeAssetDraft = path
                                }
                            }
                            .buttonStyle(SecondaryButton())
                            .xdiveTooltip("Pick a local sound file", visibleTriggerLabel: "File…")
                            Button("Cancel") { showingAddChime = false }
                                .buttonStyle(SecondaryButton())
                            Button("Add") {
                                store.addChime(
                                    eventKind: chimeEventDraft,
                                    actorScope: chimeScopeDraft,
                                    soundMode: chimeModeDraft,
                                    soundAsset: chimeAssetDraft
                                )
                                chimeEventDraft = ""
                                showingAddChime = false
                            }
                            .buttonStyle(PrimaryButton())
                            .disabled(chimeEventDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        }
                    }
                    .padding(.horizontal, SettingsMetrics.rowHorizontalPadding)
                    .padding(.vertical, 10)
                } else {
                    SettingsRow(title: "Custom event chime", subtitle: "Play a chime or custom audio file for any actor & event") {
                        Button("+ Add chime") {
                            chimeEventDraft = ""
                            chimeScopeDraft = "*"
                            chimeModeDraft = "preconfigured"
                            chimeAssetDraft = "glass_soft"
                            withAnimation(Theme.Motion.snappy) { showingAddChime = true }
                        }
                        .buttonStyle(SecondaryButton())
                        .xdiveTooltip("Add a new event chime rule", visibleTriggerLabel: "+ Add chime")
                    }
                }
            }

            SettingsSection(title: "Quiet schedules") {
                ForEach(store.schedules) { sched in
                    SettingsRow(
                        title: sched.label,
                        subtitle: "\(sched.start_hhmm)–\(sched.end_hhmm) · \(sched.days.joined(separator: ", ")) · \(sched.posture)"
                    ) {
                        HStack(spacing: 8) {
                            Button {
                                store.removeSchedule(id: sched.id)
                            } label: {
                                Image(systemName: "trash")
                                    .font(.system(size: 11, weight: .medium))
                            }
                            .buttonStyle(SecondaryButton())
                            .xdiveTooltip("Remove schedule window")
                            .accessibilityLabel("Remove \(sched.label)")

                            Toggle("", isOn: Binding(
                                get: { sched.enabled },
                                set: { on in
                                    var updated = sched
                                    updated.enabled = on
                                    store.updateSchedule(updated)
                                }
                            ))
                            .labelsHidden()
                        }
                    }
                }

                if showingAddSchedule {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack(spacing: 8) {
                            TextField("Window name (e.g. Out of office)", text: $schedLabelDraft)
                                .textFieldStyle(.roundedBorder)
                            TextField("Posture (dnd / lock)", text: $schedPostureDraft)
                                .textFieldStyle(.roundedBorder)
                                .frame(width: 120)
                        }
                        HStack(spacing: 8) {
                            TextField("Start (22:00)", text: $schedStartDraft)
                                .textFieldStyle(.roundedBorder)
                                .frame(width: 96)
                            Text("to")
                                .font(T.caption)
                                .foregroundStyle(P.ink3)
                            TextField("End (08:00)", text: $schedEndDraft)
                                .textFieldStyle(.roundedBorder)
                                .frame(width: 96)
                            Spacer()
                            Button("Cancel") { showingAddSchedule = false }
                                .buttonStyle(SecondaryButton())
                            Button("Add") {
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
                            .buttonStyle(PrimaryButton())
                            .disabled(schedLabelDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        }
                    }
                    .padding(.horizontal, SettingsMetrics.rowHorizontalPadding)
                    .padding(.vertical, 10)
                } else {
                    SettingsRow(title: "Do Not Disturb & Out of Office", subtitle: "Automatically mute chimes and route drops to inbox") {
                        Button("+ Add schedule") {
                            schedLabelDraft = ""
                            schedStartDraft = "22:00"
                            schedEndDraft = "08:00"
                            schedPostureDraft = "dnd"
                            withAnimation(Theme.Motion.snappy) { showingAddSchedule = true }
                        }
                        .buttonStyle(SecondaryButton())
                        .xdiveTooltip("Add a quiet hours or out-of-office schedule", visibleTriggerLabel: "+ Add schedule")
                    }
                }
            }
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

// MARK: - Settings Section 3: Permissions & Spend (`Auto / Ask / Off` + Daily / Weekly / Monthly Spend Caps)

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

    var body: some View {
        VStack(alignment: .leading, spacing: SettingsMetrics.sectionSpacing) {
            SettingsSection(title: "Tool permissions") {
                ForEach(store.rules) { rule in
                    SettingsRow(
                        title: rule.label,
                        subtitle: rule.actor_scope == "*" ? "\(rule.tool_id) · all actors" : "\(rule.tool_id) · \(rule.actor_scope)"
                    ) {
                        HStack(spacing: 8) {
                            SettingsSegmentedControl(
                                selection: Binding(
                                    get: { rule.decision },
                                    set: { store.setDecision(ruleID: rule.id, decision: $0) }
                                ),
                                options: decisionOptions,
                                accessibilityLabel: "\(rule.label) permission"
                            )
                            .frame(width: 186)

                            Button {
                                store.removeRule(id: rule.id)
                            } label: {
                                Image(systemName: "trash")
                                    .font(.system(size: 11, weight: .medium))
                            }
                            .buttonStyle(SecondaryButton())
                            .xdiveTooltip("Remove permission rule")
                            .accessibilityLabel("Remove \(rule.label)")
                        }
                    }
                }

                if showingAddRule {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack(spacing: 8) {
                            TextField("Actor (* = all)", text: $ruleActorDraft)
                                .textFieldStyle(.roundedBorder)
                                .frame(width: 120)
                            TextField("Tool ID (e.g. git_push)", text: $ruleToolDraft)
                                .textFieldStyle(.roundedBorder)
                            TextField("Label", text: $ruleLabelDraft)
                                .textFieldStyle(.roundedBorder)
                        }
                        HStack(spacing: 8) {
                            SettingsSegmentedControl(
                                selection: $ruleDecisionDraft,
                                options: decisionOptions,
                                accessibilityLabel: "Default permission for new rule"
                            )
                            .frame(width: 186)
                            Spacer()
                            Button("Cancel") { showingAddRule = false }
                                .buttonStyle(SecondaryButton())
                            Button("Add") {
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
                            .buttonStyle(PrimaryButton())
                            .disabled(ruleToolDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        }
                    }
                    .padding(.horizontal, SettingsMetrics.rowHorizontalPadding)
                    .padding(.vertical, 10)
                } else {
                    SettingsRow(title: "Custom tool rule", subtitle: "Set Auto, Ask, or Off for any actor and tool") {
                        Button("+ Add rule") {
                            ruleActorDraft = "*"
                            ruleToolDraft = ""
                            ruleLabelDraft = ""
                            ruleDecisionDraft = ToolGateRuleItem.decisionAsk
                            withAnimation(Theme.Motion.snappy) { showingAddRule = true }
                        }
                        .buttonStyle(SecondaryButton())
                        .xdiveTooltip("Add a custom 3-state permission rule", visibleTriggerLabel: "+ Add rule")
                    }
                }
            }

            SettingsSection(title: "Spend caps") {
                spendRow(title: "Daily cap", value: store.spendCaps.daily_usd) { next in
                    store.updateSpendCaps(daily: next, weekly: store.spendCaps.weekly_usd, monthly: store.spendCaps.monthly_usd)
                }
                spendRow(title: "Weekly cap", value: store.spendCaps.weekly_usd) { next in
                    store.updateSpendCaps(daily: store.spendCaps.daily_usd, weekly: next, monthly: store.spendCaps.monthly_usd)
                }
                spendRow(title: "Monthly cap", value: store.spendCaps.monthly_usd) { next in
                    store.updateSpendCaps(daily: store.spendCaps.daily_usd, weekly: store.spendCaps.weekly_usd, monthly: next)
                }
            }
        }
    }

    private func spendRow(title: String, value: Double, onCommit: @escaping (Double) -> Void) -> some View {
        SettingsRow(title: title, subtitle: "Maximum spend allowed before asking for confirmation") {
            HStack(spacing: 6) {
                Text("$")
                    .font(T.mono)
                    .foregroundStyle(P.ink3)
                TextField(
                    title,
                    value: Binding(
                        get: { value },
                        set: { onCommit(max(0, $0)) }
                    ),
                    format: .number.precision(.fractionLength(0...2))
                )
                .font(T.mono)
                .textFieldStyle(.roundedBorder)
                .multilineTextAlignment(.trailing)
                .frame(width: 88)
                .accessibilityLabel(title)
                Text(store.spendCaps.currency)
                    .font(T.caption)
                    .foregroundStyle(P.ink3)
            }
        }
    }
}
