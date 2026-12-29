import ScreenLookMacChrome
import SwiftUI
import XdiveClient
import XdiveCore

/// Who does one thing for xdive, such as thinking or hearing: somebody from the list, or a server of the person's own.
struct WhoDoesIt<Beneath: View>: View {
    let title: String
    var canAddServer = true
    let verb: String
    /// What somebody outside gets.
    let gives: Disclosure.Sent
    @ObservedWhileSeen var state: AppState
    /// Nil until the service has answered.
    let picked: String?
    let options: [ScreenLookDropdownOption<String>]
    var placeholder = ""
    let trouble: String?
    /// What is on its way for this, and how to stop it.
    var coming: (words: String, stop: () -> Void)?
    let own: [ThinksWith.Own]
    var addressHint = "Address (e.g. http://192.168.1.20:8080/v1)"
    /// What a server can have besides its name and address.
    var extra = (name: "Which AI on it (optional)", isSecret: false)
    /// Who has to be allowed before this one can be picked.
    let asksFor: (String) -> String?
    let load: () async -> Void
    /// These three say what went wrong. A new server that can be picked at once comes back, too.
    let pick: (String) async -> String?
    let add: (_ name: String, _ address: String, _ extra: String) async -> (pick: String?, problem: String?)
    let remove: (String) async -> String?
    /// Nil where no server can be off.
    var turnOn: ((ThinksWith.Own) async -> String?)?
    @ViewState var isAdding = false
    @ViewBuilder let beneath: () -> Beneath

    /// Picked, and on its way to the service.
    @ViewState private var picking: String?
    /// Somebody who doesn't get anything from the person yet.
    @ViewState private var asking: Asked?
    @ViewState private var problem: String?
    @ViewState private var isTrying = false
    @ViewState private var name = ""
    @ViewState private var address = ""
    @ViewState private var more = ""

    private struct Asked { var pick, name, company: String }
    private static var addsServer: String { "+" }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            SettingsRow(title: title, subtitle: coming?.words ?? (isAdding ? nil : problem) ?? trouble, subtitleColor: coming == nil ? P.cutaway : P.ink3) {
                if trouble == AppState.noService || (picked == nil && trouble != nil) {
                    ScreenLookTactileButton(title: "Try again", variant: .secondary) { Task { await load() } }
                } else {
                    HStack(spacing: Theme.Space.s8) {
                        ScreenLookDropdown(
                            selection: Binding(get: { (coming == nil ? picking : nil) ?? picked ?? "" }, set: { choose($0) }),
                            options: options + (canAddServer ? [ScreenLookDropdownOption(value: Self.addsServer, label: "Your own server…", symbol: "plus", isDividerBefore: true)] : []),
                            placeholder: placeholder,
                            minWidth: SettingsMetrics.listWidth,
                            maxWidth: SettingsMetrics.listWidth,
                            popoverMinWidth: 300,
                            accessibilityLabel: title
                        )
                        if let coming { ScreenLookTactileButton(title: "Cancel", variant: .secondary, action: coming.stop) }
                    }
                }
            }
            beneath()
            ForEach(own) { server in
                SettingsRow(title: server.label, subtitle: server.why ?? (server.is_off == true ? "Turned off" : server.base_url), subtitleColor: server.why == nil ? P.ink3 : P.cutaway) {
                    HStack(spacing: Theme.Space.s8) {
                        if let turnOn, server.is_off == true, server.why == nil {
                            ScreenLookTactileButton(title: "Turn on", variant: .secondary) {
                                guard !state.isReplayedInput() else { return }
                                Task { problem = await turnOn(server) }
                            }
                        }
                        ScreenLookTactileButton(symbol: "trash", variant: .destructive, tooltip: "Remove \(server.label)") {
                            guard !state.isReplayedInput() else { return }
                            Task { problem = await remove(server.id) }
                        }
                    }
                }
            }
            if isAdding {
                SettingsAddForm(canAdd: canAdd, isTrying: isTrying, problem: problem, cancel: { (isAdding, problem) = (false, nil) }, add: addServer) {
                    HStack(spacing: Theme.Space.s8) {
                        ScreenLookTextField(placeholder: "Name (e.g. Studio Mac)", text: $name).frame(width: 176)
                        ScreenLookTextField(placeholder: addressHint, text: $address, onSubmit: addServer)
                    }
                    ScreenLookTextField(placeholder: extra.name, text: $more, isSecure: extra.isSecret, onSubmit: addServer)
                }
            }
        }
        .confirmationDialog(
            "\(verb) with \(asking?.name ?? "")?",
            isPresented: Binding(get: { asking != nil }, set: { if !$0 { asking = nil } }),
            titleVisibility: .visible,
            presenting: asking
        ) { asked in
            Button("Use \(asked.name)") {
                guard !state.isReplayedInput(), asksFor(asked.pick) == asked.company else { return }
                if state.consent.accepted != nil { state.consent.accept([asked.company]) }
                save(asked.pick)
            }
            Button("Cancel", role: .cancel) {}
        } message: { asked in
            Text(gives.line(to: asked.company))
        }
    }

    private func choose(_ id: String, called name: String? = nil) {
        guard !state.isReplayedInput() else { return }
        if canAddServer, id == Self.addsServer {
            (isAdding, problem) = (true, nil)
        } else if let company = asksFor(id) {
            asking = Asked(pick: id, name: name ?? options.first { $0.value == id }?.label ?? id, company: company)
        } else {
            save(id)
        }
    }

    private func save(_ id: String) {
        picking = id
        Task {
            problem = await pick(id)
            if picking == id { picking = nil }
        }
    }

    private var canAdd: Bool { ![name, address].contains { $0.trimmingCharacters(in: .whitespaces).isEmpty } }

    private func addServer() {
        guard !state.isReplayedInput(), canAdd, !isTrying else { return }
        isTrying = true
        Task {
            let new = await add(name, address, more.trimmingCharacters(in: .whitespacesAndNewlines))
            (isTrying, problem) = (false, new.problem)
            guard new.problem == nil, isAdding else { return }
            if let id = new.pick { choose(id, called: name) }
            (isAdding, name, address, more) = (false, "", "", "")
        }
    }
}

/// Who hears the person, or who speaks: whoever is picked does it from the next sentence on.
struct WhoHearsOrSpeaks: View {
    let part: VoicePart
    @ObservedWhileSeen var state: AppState
    @ObservedWhileSeen var store: VoiceStackStore
    @ObservedWhileSeen var models: SpeechModels
    /// The form for a server is open from the start.
    var isAdding = false

    private var engines: [VoiceEngine] { store.snapshot?.engines(part) ?? [] }

    var body: some View {
        WhoDoesIt(
            title: part.title,
            verb: part == .live ? "Talk live" : part == .hearing ? "Hear" : "Speak",
            gives: part == .speaking ? .speech : .voice,
            state: state,
            picked: store.snapshot.map { $0.picked(part) ?? "" },
            options: VoiceEngine.options(engines, canDownload: models.coming == nil),
            placeholder: store.snapshot?.picked(part).map(VoiceStackStore.friendlyVoiceLabel) ?? "",
            trouble: store.snapshot == nil || store.errorMessage == AppState.noService ? store.errorMessage : store.snapshot?.trouble(part),
            coming: coming,
            own: engines.filter { $0.is_own == true }.map { .init(id: $0.id, label: $0.name, base_url: $0.default_base_url) },
            addressHint: part == .live ? "Address (e.g. wss://192.168.1.20:8790/live)" : "Address (e.g. http://192.168.1.20:8080/v1)",
            asksFor: asksFor,
            load: store.refresh,
            pick: pick,
            add: { await addServer($0, $1, $2) },
            remove: { await store.removeServer(part.rawValue, $0) ? nil : store.errorMessage },
            isAdding: isAdding
        ) {
            if part == .hearing { ForEach(models.here, id: \.self, content: downloaded) }
        }
    }

    func addServer(_ name: String, _ address: String, _ model: String = "") async -> (pick: String?, problem: String?) {
        var more: [String: Any] = model.isEmpty ? [:] : ["model": model]
        if part == .live { more["wire_dialect"] = "openai_realtime_ws" }
        let id = await store.addServer(part.rawValue, name: name, address: address, more)
        return (id, id == nil ? store.errorMessage : nil)
    }

    func asksFor(_ id: String) -> String? {
        guard let engine = store.snapshot?.engine(part, id) else { return nil }
        return engine.company.flatMap { state.consent.covers([$0]) ? nil : $0 }
    }

    private var coming: (words: String, stop: () -> Void)? {
        guard let coming = models.coming, let engine = engines.first(where: { $0.download?.group == coming.group }) else { return nil }
        return ("Downloading \(engine.name), \(Int(coming.part * 100))%", models.cancel)
    }

    private func downloaded(_ model: String) -> some View {
        let about = models.about(model), problem = models.problems[model]
        let name = engines.first { $0.id == about?.hears }?.name ?? model
        return SettingsRow(title: name, subtitle: problem ?? about?.bytes.formatted(.byteCount(style: .file)), subtitleColor: problem == nil ? P.ink3 : P.cutaway) {
            ScreenLookTactileButton(symbol: "trash", variant: .destructive, tooltip: "Remove \(name)") {
                guard !state.isReplayedInput() else { return }
                Task {
                    let words = BigQuestionWords("Remove \(name)?", text: "You can download it again.", press: "Remove", later: "Keep it", takesAway: true)
                    guard await BigQuestionWindow.ask(words, over: NSApp.keyWindow, thing: { BigQuestionThing.symbol("waveform") }).answer == .press, !state.isReplayedInput() else { return }
                    await models.remove(model)
                    await store.refresh()
                }
            }
            .disabled(models.coming != nil || models.removing != nil)
        }
    }

    /// Somebody who has to be downloaded is picked once they are here, unless the person has picked somebody else by then.
    func pick(_ id: String) async -> String? {
        if let engine = store.snapshot?.engine(part, id), engine.missing != nil, let group = engine.download?.group {
            let before = store.snapshot?.picked(part)
            guard await models.bring(group) else { return models.problems[group] }
            // A voice needs a moment to start.
            for wait in 0 ..< 30 {
                if wait > 0 { try? await Task.sleep(for: .seconds(1)) }
                await store.refresh()
                if store.snapshot?.engine(part, id)?.missing == nil { break }
            }
            guard store.snapshot?.picked(part) == before else { return nil }
        }
        return await store.update([part.pick: id])
    }
}

/// One choice that the service keeps under `key`.
struct VoiceChoiceRow<Beside: View>: View {
    let title: String
    var subtitle: String?
    let key: String
    let picked: String?
    let options: [ScreenLookDropdownOption<String>]
    @ObservedWhileSeen var store: VoiceStackStore
    let isReplayedInput: () -> Bool
    @ViewBuilder let beside: () -> Beside
    @ViewState private var picking: String?
    @ViewState private var problem: String?

    var body: some View {
        SettingsRow(title: title, subtitle: problem ?? subtitle, subtitleColor: problem == nil ? P.ink3 : P.cutaway) {
            HStack(spacing: Theme.Space.s8) {
                beside()
                ScreenLookDropdown(
                    selection: Binding(get: { picking ?? picked ?? "" }, set: { id in
                        guard !isReplayedInput() else { return }
                        picking = id
                        Task {
                            problem = await store.update([key: id])
                            if picking == id { picking = nil }
                        }
                    }),
                    options: options,
                    placeholder: "",
                    minWidth: SettingsMetrics.listWidth,
                    maxWidth: SettingsMetrics.listWidth,
                    popoverMinWidth: 300,
                    accessibilityLabel: title
                )
            }
        }
    }
}
