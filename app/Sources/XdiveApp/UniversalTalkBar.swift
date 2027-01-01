import TrillionScreens
import AppKit
import ScreenLookMacChrome
import SwiftUI
import UniformTypeIdentifiers
import XdiveClient
import XdiveCore

/// Stable IDs are the address. The empty array is never passed to actor_steer.
struct TalkAudience: Equatable {
    let name: String
    let ids: [String]

    init(_ actors: [ActorSeen], name: String? = nil) {
        ids = actors.map(\.id)
        self.name = name ?? ListFormatter.localizedString(byJoining: actors.map { ActiveActors.shortName(for: $0.name) })
    }

    func adding(_ more: [String]) -> [String] {
        var seen = Set<String>()
        return (ids + more).filter { seen.insert($0).inserted }
    }
}

/// The draft belongs to a conversation. A screen change never silently moves it to another actor.
struct DirectTalk: View {
    let state: AppState
    let actor: ActorSeen
    var beginning: String? = nil
    var deliver: ((ActorSeen, String) async -> Bool)? = nil
    @ViewState private var text = ""
    @FocusState private var focus: Bool

    init(state: AppState, actor: ActorSeen, beginning: String? = nil, deliver: ((ActorSeen, String) async -> Bool)? = nil) {
        self.state = state
        self.actor = actor
        self.beginning = beginning
        self.deliver = deliver
        _text = ViewState(initialValue: ActorHoverGlanceCard.drafts[actor.id] ?? beginning ?? "")
    }

    var body: some View {
        UniversalTalkBar(state: state, draft: $text, focus: $focus, audience: TalkAudience([actor]), deliver: deliver)
            .onAppear { focus = true }
            .onChange(of: text) { _, value in
                ActorHoverGlanceCard.drafts[actor.id] = value.isEmpty || value == beginning ? nil : value
            }
            .onReceive(ActorHoverGlanceCard.kept) { id in
                if id == actor.id { text = ActorHoverGlanceCard.drafts[id] ?? "" }
            }
    }
}

struct UniversalTalkBar: View {
    @ObservedObject var state: AppState
    @Binding var draft: String
    var focus: FocusState<Bool>.Binding
    let audience: TalkAudience
    var room = false
    var initiallyPicking = false
    var pickerChanged: ((Bool) -> Void)?
    var registerDismiss: ((@escaping () -> Void) -> Void)?
    var chat: (() -> Void)?
    var roomTalkStatus: String?
    var roomHearingBlocked = false
    var deliver: ((ActorSeen, String) async -> Bool)?
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.popoverShotStatic) private var shotStatic
    @StateObject private var dictation = LosslessVoiceDictationController()
    @ViewState private var mentionPickerForcedOpen = false
    @ViewState private var mentionPickerSuppressed = false
    @ViewState private var mentionHighlightedIndex = 0
    @ViewState private var mentionHoveredIndex: Int?
    @ViewState private var attachment: Attachment?
    @ViewState private var sending = false
    @ViewState private var result: String?
    @ViewState private var selected: [String: String] = [:]
    @ViewState private var dictationBaseDraft = ""

    /// Append-never-overwrite join: keeps any typed draft prefix intact when voice dictation streams or completes.
    static func appendedDraft(base: String, spoken: String) -> String {
        let lhs = base.trimmingCharacters(in: .whitespacesAndNewlines)
        let rhs = spoken.trimmingCharacters(in: .whitespacesAndNewlines)
        if lhs.isEmpty { return rhs }
        if rhs.isEmpty { return lhs }
        return "\(lhs) \(rhs)"
    }

    private var recipients: [ActorSeen] { OrganizedActorsView.available(room ? state.liveAgents : state.displayedActors, resting: room) }
    private var addresses: [String] {
        let kept = selected.filter { TeammatesSelection.containsMention($0.value, in: draft) }
        let typed = TeammatesSelection.resolveMentionedActorIDs(in: draft, actors: recipients)
        return audience.adding(kept.keys.sorted() + typed)
    }
    private var targets: [ActorSeen] {
        let byID = Dictionary(recipients.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return addresses.compactMap { byID[$0] }
    }
    private var ready: Bool { !audience.ids.isEmpty && addresses.count == targets.count }
    private var live: Bool { state.live || state.voiceCaptureMode == .liveDuplex }
    private var dictating: Bool { room ? state.voiceCaptureMode == .turnDictate : dictation.isListening }
    private var canSend: Bool { ready && !sending && (attachment != nil || !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty) }
    private var placeholder: String {
        audience.name.isEmpty ? "Choose who to talk to" : "Message \(audience.name)…"
    }

    private var partialSpeech: String? {
        guard room, state.voiceCaptureMode == .turnTalk, !roomHearingBlocked else { return nil }
        let words = state.liveVoicePartialText
        return words.isEmpty ? nil : words
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Space.s8) {
            if let result { Text(CompanionNotice.displayLine(result)).font(T.caption).foregroundStyle(P.ink2) }
            if let error = dictation.errorText { Text(error).font(T.caption) }
            if !ready { Text("Choose someone who’s here.").font(T.body) }
            if addresses != audience.ids {
                Text("To \(TalkAudience(targets).name)").font(T.body)
            }
            if !room && !dictating { Hearing(model: state.overlay.model) }
            if (!room && live) || (room && dictating) {
                PopoverLiveWaveView(meter: state.overlay.model.audioMeter, active: true, silent: state.isMicOff,
                                    shortcutWords: state.companion.talk.words, reduceMotion: Theme.Motion.reduce,
                                    shotStatic: shotStatic, height: 22) {
                    if dictating { finish(false) } else { toggleLive() }
                }
            }
            if isMentionPickerVisible { inlineMentionPickerDropdown(options: filteredMentionOptions) }
            VStack(alignment: .leading, spacing: Theme.Space.s4) {
                if let attachment {
                    HStack {
                        if let image = attachment.preview {
                            Image(nsImage: image).resizable().scaledToFit().frame(width: 44, height: 36)
                        }
                        Text(attachment.name).lineLimit(1).truncationMode(.middle)
                        ScreenLookTactileButton(symbol: "xmark", variant: .subtle, accessibilityLabelText: "Remove attachment") { self.attachment = nil }
                    }
                }
                input.padding(.horizontal, Theme.Space.s4).padding(.top, Theme.Space.s4)
                controls
            }
            .padding(PopoverRoomMetrics.composerRailInset)
            .background { BorderlessTonalGlassWell(cornerRadius: PopoverRoomMetrics.composerTrayRadius, focused: focus.wrappedValue) }
            .disabled(sending)
            .onDrop(of: [.fileURL, .image], isTargeted: nil, perform: drop)
        }
        .onAppear {
            mentionPickerForcedOpen = initiallyPicking
            registerDismiss? { dismissMentionPicker() }
            pickerChanged?(isMentionPickerVisible)
        }
        .onChange(of: isMentionPickerVisible) { _, open in pickerChanged?(open) }
        .onChange(of: draft) { old, new in
            if old.isEmpty, !new.isEmpty, !state.isReplayedInput() { state.startsToWrite() }
            selected = selected.filter { TeammatesSelection.containsMention($0.value, in: new) }
            if new.isEmpty && room { state.boxShowsWhatWasSaid() }
            mentionPickerSuppressed = false
            mentionHighlightedIndex = 0
            if activeMentionQuery == nil { mentionPickerForcedOpen = false }
        }
        .onChange(of: state.dictationDraftText) { _, words in
            if room && !words.isEmpty { draft = Self.appendedDraft(base: dictationBaseDraft, spoken: words) }
        }
        .onChange(of: state.dictationFinalEvent) { _, event in
            guard room, let event, !event.text.isEmpty else { return }
            state.boxShowsWhatWasSaid()
            draft = Self.appendedDraft(base: dictationBaseDraft, spoken: event.text)
            dictationBaseDraft = ""
            if event.autoSend { send(spoken: true) } else { focus.wrappedValue = true }
        }
        .onChange(of: dictation.isListening) { _, listening in
            if !room, !listening, ActorHoverGlanceCard.hearing?.id == audience.ids.first { ActorHoverGlanceCard.hearing = nil }
        }
        .onDisappear {
            pickerChanged?(false)
            if !room { ActorHoverGlanceCard.stopHearing(audience.ids.first) }
        }
    }

    private struct Hearing: View {
        @ObservedObject var model: BuddyModel
        var body: some View {
            if let words = model.hears?.words { Text(words).font(T.headline).foregroundStyle(P.ink) }
        }
    }

    @ViewBuilder private var input: some View {
        if shotStatic || dictation.isListening {
            let shown = dictation.isListening ? Self.appendedDraft(base: draft, spoken: dictation.partialText) : draft
            Text(shown.isEmpty ? roomTalkStatus ?? placeholder : shown)
                .font(T.body).foregroundStyle(shown.isEmpty ? P.ink2 : P.ink)
                .frame(maxWidth: .infinity, minHeight: 20, alignment: .leading)
        } else {
            TextField(roomTalkStatus == nil ? placeholder : "", text: $draft, axis: .vertical)
                .textFieldStyle(.plain)
                .font(.system(size: 13.5, weight: .regular))
                .foregroundStyle(P.ink)
                .lineLimit(1...4)
                .focused(focus)
                .onSubmit {
                    if isMentionPickerVisible {
                        let opts = filteredMentionOptions
                        let idx = min(max(0, mentionHighlightedIndex), max(0, opts.count - 1))
                        if idx < opts.count {
                            selectMentionOption(opts[idx])
                        }
                    } else {
                        send()
                    }
                }
                .onKeyPress(.downArrow) {
                    guard isMentionPickerVisible else { return .ignored }
                    let count = min(filteredMentionOptions.count, 6)
                    guard count > 0 else { return .ignored }
                    mentionHighlightedIndex = (mentionHighlightedIndex + 1) % count
                    return .handled
                }
                .onKeyPress(.upArrow) {
                    guard isMentionPickerVisible else { return .ignored }
                    let count = min(filteredMentionOptions.count, 6)
                    guard count > 0 else { return .ignored }
                    mentionHighlightedIndex = (mentionHighlightedIndex - 1 + count) % count
                    return .handled
                }
                .onKeyPress(.escape) {
                    guard isMentionPickerVisible else { return .ignored }
                    dismissMentionPicker()
                    return .handled
                }
                .onKeyPress(keys: [.return]) { press in
                    if press.modifiers.contains(.shift) {
                        return .ignored
                    }
                    if isMentionPickerVisible {
                        let opts = filteredMentionOptions
                        let idx = min(max(0, mentionHighlightedIndex), max(0, opts.count - 1))
                        if idx < opts.count {
                            selectMentionOption(opts[idx])
                            return .handled
                        }
                    }
                    send()
                    return .handled
                }
                .accessibilityLabel(roomTalkStatus ?? placeholder)
                .overlay(alignment: .leading) {
                    if draft.isEmpty, let line = partialSpeech ?? roomTalkStatus {
                        Text(line)
                            .font(.system(size: 13.5, weight: .regular))
                            .foregroundStyle(P.ink3)
                            .lineLimit(1)
                            .truncationMode(partialSpeech == nil ? .tail : .head)
                            .allowsHitTesting(false)
                            .accessibilityHidden(true)
                    }
                }
        }
    }

    private var controls: some View {
        HStack(spacing: Theme.Space.s4) {
            if dictating {
                ScreenLookTactileButton(symbol: "xmark", variant: .subtle, accessibilityLabelText: "Cancel dictation") {
                    if room {
                        state.cancelTurnDictation()
                        if !dictationBaseDraft.isEmpty {
                            draft = dictationBaseDraft
                            dictationBaseDraft = ""
                        }
                    } else {
                        dictation.cancel()
                    }
                }
                Spacer()
                ScreenLookTactileButton(title: "Stop and edit", symbol: "waveform", variant: .subtle) { finish(false) }
                ScreenLookTactileButton(symbol: "arrow.up", variant: .primary, accessibilityLabelText: "Finish dictating and send") { finish(true) }
                    .disabled(!ready)
            } else {
                ScreenLookTactileButton(symbol: "at", variant: .subtle, isActive: isMentionPickerVisible, accessibilityLabelText: "Add someone", action: toggleMentionPickerButton)
                ScreenLookTactileButton(symbol: "paperclip", variant: .subtle, accessibilityLabelText: "Attach a file", action: chooseFile)
                ScreenLookTactileButton(symbol: "doc.on.clipboard", variant: .subtle, accessibilityLabelText: "Paste", action: paste)
                if let chat { ScreenLookTactileButton(symbol: "bubble.left.and.bubble.right", variant: .subtle, accessibilityLabelText: "Room messages", action: chat) }
                Spacer(minLength: 0)
                if room && live {
                    PopoverLiveWaveView(meter: state.overlay.model.audioMeter, active: true, silent: state.isMicOff || roomHearingBlocked,
                                        shortcutWords: state.companion.talk.words, reduceMotion: Theme.Motion.reduce,
                                        shotStatic: shotStatic, height: ScreenLookControlMetrics.height, onTap: toggleLive)
                } else {
                    ScreenLookTactileButton(title: live ? "End live" : "Live", symbol: "waveform", variant: .subtle, isActive: live, action: toggleLive)
                        .disabled(!live && !ready)
                }
                if live {
                    ScreenLookTactileButton(symbol: state.isMicOff ? "mic.slash.fill" : "mic.fill", variant: .subtle, accessibilityLabelText: PopoverView.micMuteTooltip(isMicMuted: state.isMicOff)) {
                        if !state.isReplayedInput() { state.toggleMicMute() }
                    }
                } else {
                    ScreenLookTactileButton(symbol: "mic.fill", variant: .subtle, accessibilityLabelText: "Dictate message", action: dictate)
                        .xdiveTooltip("Dictate")
                }
                ScreenLookTactileButton(symbol: "arrow.up", variant: canSend ? .primary : .subtle, accessibilityLabelText: "Send message") { send() }
                    .disabled(!canSend)
            }
        }
    }

    private func toggleLive() {
        guard !state.isReplayedInput() else { return }
        if live { state.setLive(false); return }
        guard ready else { return }
        let people = targets
        let ids = Set(people.map(\.id))
        let keys = AIList.keyed(state.displayedActors).filter { ids.contains($0.actor.id) }.map(\.key)
        guard keys.count == ids.count else { result = "Choose someone who’s here."; return }
        state.aiList.hears(keys)
        state.saveAudience(state.aiList.told(people.map(\.id)))
        state.setLive(true)
    }

    private func dictate() {
        guard !state.isReplayedInput() else { return }
        if room {
            dictationBaseDraft = draft.trimmingCharacters(in: .whitespacesAndNewlines)
            state.startTurnDictation()
            return
        }
        guard let id = audience.ids.first else { return }
        ActorHoverGlanceCard.stopHearing()
        dictation.onAutoCommit = { ActorHoverGlanceCard.keep($0, for: id) }
        ActorHoverGlanceCard.hearing = (id, { [dictation] in dictation.finishAndCommit() })
        dictation.start()
    }

    private func finish(_ sendNow: Bool) {
        if room { state.finishTurnDictation(autoSend: sendNow); return }
        let words = dictation.finishAndCommit()
        draft = [draft, words].filter { !$0.isEmpty }.joined(separator: " ")
        if sendNow { send(spoken: true) } else { focus.wrappedValue = true }
    }

    private func send(spoken: Bool = false) {
        guard canSend else { return }
        let people = targets, payload = attachment, original = draft
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        let voice = spoken || (room && state.wasDictated(text))
        dismissMentionPicker()
        sending = true
        result = nil
        Task { @MainActor in
            defer { sending = false }
            let success: Bool
            if let payload {
                var failed = [String]()
                for actor in people where !(await state.sendQuickDrop(to: actor, text: text, imageData: payload.image, file: payload.file)) { failed.append(actor.name) }
                success = failed.isEmpty
                if !success { result = "Couldn’t send to " + failed.joined(separator: ", ") }
            } else if people.count == 1, let deliver {
                success = await deliver(people[0], text)
            } else if !room && people.count == 1 {
                success = await state.steerActor(people[0], text: text, isSpoken: voice)
            } else if room ? await state.moments.takes(typed: text) : false {
                success = true
            } else {
                let ids = people.map(\.id)
                let reply = await state.steerPeersWithReceipt(targetIDs: ids, text: text, spoken: voice)
                let labels = Dictionary(uniqueKeysWithValues: people.map { ($0.id, ActiveActors.shortName(for: $0.name)) })
                let receipt = reply.deliveryReceipt(requestedTargetIDs: ids, labelsByID: labels)
                success = reply.ok && reply.delivered && receipt.allSucceeded
                result = reply.error ?? receipt.honestSummary(missingActionHint: "offline")
                if room && reply.delivered {
                    state.recordRoomMessage(id: "room:steer:\(UUID())", role: "user", text: text, partial: false, modality: voice ? "voice" : "typed")
                }
            }
            if success {
                if draft == original { draft = "" }
                attachment = nil
                if result == nil { result = "Sent to \(TalkAudience(people).name)" }
            } else if result == nil { result = "Couldn’t send. Try again." }
        }
    }

    private struct Attachment {
        let name: String
        var file: DropFile?
        var image: Data?
        var preview: NSImage?
    }

    private func chooseFile() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = false
        panel.begin { answer in if answer == .OK, let url = panel.url { attach(url) } }
    }

    private func attach(_ url: URL) {
        guard url.isFileURL, FileManager.default.isReadableFile(atPath: url.path) else { result = "Choose a readable file."; return }
        guard let info = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey, .contentTypeKey]),
              info.isRegularFile == true, let size = info.fileSize else { result = "Choose a file."; return }
        guard size <= 8 * 1024 * 1024 else { result = "Choose a file up to 8 MB."; return }
        if info.contentType?.conforms(to: .image) == true, let image = NSImage(contentsOf: url) {
            attach(image, name: url.lastPathComponent)
        } else if let data = try? Data(contentsOf: url), data.count == size {
            attachment = Attachment(name: url.lastPathComponent, file: DropFile(name: url.lastPathComponent, data: data,
                mime: info.contentType?.preferredMIMEType ?? "application/octet-stream"))
        } else { result = "Couldn’t read that file." }
    }

    private func attach(_ image: NSImage, name: String = "Image") {
        guard let raw = image.tiffRepresentation, let png = NSBitmapImageRep(data: raw)?.representation(using: .png, properties: [:]) else {
            result = "Choose another image."; return
        }
        attachment = Attachment(name: name, image: png, preview: image)
    }

    private func paste() {
        let board = NSPasteboard.general
        if let url = NSURL(from: board) as URL?, url.isFileURL { attach(url) }
        else if let image = NSImage(pasteboard: board) { attach(image) }
        else if let text = board.string(forType: .string) { draft += text }
        else { result = "Copy text, a file or an image first." }
    }

    private func drop(_ providers: [NSItemProvider]) -> Bool {
        guard let item = providers.first else { return false }
        if item.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
            item.loadDataRepresentation(forTypeIdentifier: UTType.fileURL.identifier) { data, _ in
                guard let data, let url = URL(dataRepresentation: data, relativeTo: nil) else { return }
                Task { @MainActor in attach(url) }
            }
        } else {
            item.loadObject(ofClass: NSImage.self) { object, _ in
                if let image = object as? NSImage { Task { @MainActor in attach(image) } }
            }
        }
        return true
    }

    var mentionCandidates: [InlineMentionOption] {
        let visible = recipients
        let avatarMap = PopoverView.distinctAvatarKeys(for: visible)
        var options: [InlineMentionOption] = []
        var seenNames = Set<String>()

        for actor in visible {
            let short = ActiveActors.shortName(for: actor.name).trimmingCharacters(in: .whitespacesAndNewlines)
            // Two with the same short name are told apart by the whole one.
            let isShared = visible.contains { $0.id != actor.id && ActiveActors.shortName(for: $0.name).lowercased() == short.lowercased() }
            let displayName = short.isEmpty || isShared ? actor.name : short
            let key = displayName.lowercased()
            guard !displayName.isEmpty, !seenNames.contains(key) else { continue }
            seenNames.insert(key)
            let work = actor.working_on?.trimmingCharacters(in: .whitespacesAndNewlines)
            let subtitle: String? = {
                if let work, !work.isEmpty { return CompanionNotice.displayLine(work) }
                return actor.isOnCall && actor.canHear != false && actor.rests != true ? "Connected" : PopoverView.peerSubtitle(for: actor)
            }()
            options.append(
                InlineMentionOption(
                    id: "mention:\(actor.id)",
                    name: displayName,
                    avatarKey: avatarMap[actor.id] ?? PopoverView.avatarIdentityKey(for: actor),
                    provider: ActiveActors.provider(for: actor, fallback: nil),
                    status: ActiveActors.status(for: actor),
                    subtitle: subtitle
                )
            )
        }
        return options
    }

    private var activeMentionQuery: InlineMentionParser.ActiveQuery? {
        InlineMentionParser.activeQuery(in: draft)
    }

    private var filteredMentionOptions: [InlineMentionOption] {
        let query = activeMentionQuery?.query ?? ""
        return InlineMentionParser.filter(mentionCandidates, query: query)
    }

    private var isMentionPickerVisible: Bool {
        guard !mentionPickerSuppressed else { return false }
        let triggered = mentionPickerForcedOpen || activeMentionQuery != nil
        return triggered && !filteredMentionOptions.isEmpty
    }

    private func dismissMentionPicker() {
        mentionPickerForcedOpen = false
        mentionPickerSuppressed = activeMentionQuery != nil
        mentionHighlightedIndex = 0
        mentionHoveredIndex = nil
    }

    private func toggleMentionPickerButton() {
        if isMentionPickerVisible {
            dismissMentionPicker()
            if draft.hasSuffix(" @") {
                draft.removeLast(2)
            } else if draft == "@" {
                draft = ""
            }
            return
        }
        mentionPickerSuppressed = false
        mentionPickerForcedOpen = true
        mentionHighlightedIndex = 0
        draft = InlineMentionParser.insertTrigger(into: draft)
        focus.wrappedValue = true
    }

    static func originalChat(in items: [InstalledHarnessItem]) -> InstalledHarnessItem? {
        items.first { $0.is_host && $0.openPrecision == "exact_thread" }
    }

    private func openOriginalChat(_ actor: ActorSeen) {
        Task { @MainActor in
            let routes = await state.cachedHarnesses(for: actor, forceRefresh: true)
            guard let host = Self.originalChat(in: routes),
                  let current = recipients.first(where: { $0.id == actor.id }),
                  current.canonicalKey == actor.canonicalKey, current.sessionId == actor.sessionId else {
                result = "This AI hasn’t shared a link to its chat."
                return
            }
            result = nil
            state.openActor(current, in: host)
        }
    }

    private func selectMentionOption(_ option: InlineMentionOption) {
        let id = String(option.id.dropFirst("mention:".count))
        selected[id] = option.name
        draft = InlineMentionParser.insert(option, into: draft)
        mentionPickerForcedOpen = false
        mentionPickerSuppressed = false
        mentionHighlightedIndex = 0
        mentionHoveredIndex = nil
        focus.wrappedValue = true
    }

    @ViewBuilder
    private func inlineMentionPickerDropdown(options: [InlineMentionOption]) -> some View {
        let clampedHighlight = min(max(0, mentionHighlightedIndex), max(0, options.count - 1))
        let outerRadius = PopoverRoomMetrics.mentionOuterRadius
        let inset = PopoverRoomMetrics.mentionInset
        let innerRadius = PopoverRoomMetrics.mentionRowRadius

        VStack(alignment: .leading, spacing: 2) {
            HStack {
                Text("Mention")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(P.ink3)
                Spacer(minLength: 6)
                Text("↑↓ · ↵")
                    .font(.system(size: 9.5, weight: .medium).monospacedDigit())
                    .foregroundStyle(P.ink3)
            }
            .padding(.horizontal, 6)
            .padding(.top, 2)
            .padding(.bottom, 2)

            ForEach(Array(options.prefix(6).enumerated()), id: \.element.id) { index, option in
                let isHighlighted = index == clampedHighlight || mentionHoveredIndex == index
                HStack(spacing: Theme.Space.s4) {
                    Button {
                        selectMentionOption(option)
                    } label: {
                        HStack(spacing: 8) {
                            ActorIdentityStack(
                                actorId: option.avatarKey,
                                size: 20,
                                status: option.status,
                                provider: option.provider
                            )

                            VStack(alignment: .leading, spacing: 1) {
                                Text(CompanionNotice.displayLine(option.name))
                                    .font(.system(size: 12, weight: .semibold))
                                    .foregroundStyle(P.ink)
                                    .lineLimit(1)
                                if let subtitle = option.subtitle, !subtitle.isEmpty {
                                    Text(subtitle)
                                        .font(.system(size: 10.5, weight: .regular))
                                        .foregroundStyle(P.ink3)
                                        .lineLimit(1)
                                        .truncationMode(.tail)
                                }
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)

                            if index == clampedHighlight {
                                Text("↵")
                                    .font(.system(size: 10, weight: .semibold))
                                    .foregroundStyle(P.ink3)
                                    .padding(.horizontal, 4)
                            }
                        }
                        .padding(.horizontal, 7)
                        .padding(.vertical, 5)
                        .background(
                            RoundedRectangle(cornerRadius: innerRadius, style: .continuous)
                                .fill(isHighlighted ? P.glassHover : Color.clear)
                        )
                        .contentShape(RoundedRectangle(cornerRadius: innerRadius, style: .continuous))
                    }
                    .buttonStyle(.plain)
                    .onHover { hovering in
                        if hovering {
                            mentionHoveredIndex = index
                            mentionHighlightedIndex = index
                        } else if mentionHoveredIndex == index {
                            mentionHoveredIndex = nil
                        }
                    }
                    .accessibilityLabel("Mention \(CompanionNotice.displayLine(option.name))")
                    if let actor = recipients.first(where: { "mention:\($0.id)" == option.id }) {
                        ScreenLookTactileButton(symbol: "arrow.up.right.square", variant: .subtle, tooltip: "Open original chat",
                                                accessibilityLabelText: "Open original chat for \(CompanionNotice.displayLine(option.name))") {
                            openOriginalChat(actor)
                        }
                    }
                }
            }
        }
        .padding(inset)
        .background(
            RoundedRectangle(cornerRadius: outerRadius, style: .continuous)
                .fill(P.popoverGlassBacking)
        )
        .shadow(color: Color.black.opacity(colorScheme == .dark ? 0.34 : 0.12), radius: 12, x: 0, y: 4)
    }

}
