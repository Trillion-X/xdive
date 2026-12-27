import ScreenLookMacChrome
import SwiftUI
import XdiveClient
import XdiveCore

/// Who can think for xdive's own voice, as the service lists them (`GET /api/voice-stack/thinks-with`).
struct ThinksWith: Decodable, Equatable {
    struct Picked: Codable, Equatable {
        /// "anthropic:claude-haiku-5-5"; nil for the model on this Mac.
        var pick: String?
        var name: String?
        /// Who gets what the person says; nil when it stays on this Mac.
        var company: String?
    }
    struct ThisMac: Decodable, Equatable {
        var name: String
        var missing: String?
    }
    struct Model: Decodable, Equatable {
        var id: String
        var name: String
        /// Who gets the words with this one. Behind a router that is another company for each model.
        var company: String?
    }
    struct Maker: Decodable, Equatable {
        var id: String
        var name: String
        var company: String?
        /// Why it has no models right now.
        var missing: String?
        var models: [Model]
    }
    /// A server the person added.
    struct Own: Decodable, Equatable, Identifiable {
        var id: String
        var label: String
        var base_url: String
        var has_key: Bool?
        /// What keeps xdive from asking it.
        var why: String?
        /// The person had turned it off in an earlier version.
        var is_off: Bool?

        func keyToDelete(remaining: [Own]) -> String? {
            guard has_key == true else { return nil }
            let account = BrainLaunch.keyAccount(ofServer: id)
            // The list can still be the one from before the removal, when asking for a new one failed.
            return remaining.contains { $0.id != id && BrainLaunch.keyAccount(ofServer: $0.id) == account } ? nil : account
        }
    }

    var active: Picked
    var this_mac: ThisMac
    var makers: [Maker]
    var own: [Own]

    func maker(of pick: String) -> Maker? { makers.first { pick.hasPrefix($0.id + ":") } }

    /// Everything there is, under the name of who has it. The value is what the service takes; "" is the model on this Mac.
    var options: [ScreenLookDropdownOption<String>] {
        [ScreenLookDropdownOption(value: "", label: this_mac.name, subtitle: this_mac.missing, group: "On this Mac")] + makers.flatMap { maker in
            maker.models.isEmpty
                ? [ScreenLookDropdownOption(value: maker.id + ":", label: maker.missing ?? "No models", group: maker.name, isEnabled: false)]
                : maker.models.map { ScreenLookDropdownOption(value: "\(maker.id):\($0.id)", label: $0.name, group: maker.name) }
        }
    }

    /// Who has to be allowed first, before this one gets what the person says.
    func asksFor(_ pick: String, _ consent: Disclosure.Consent) -> String? {
        guard let maker = maker(of: pick) else { return nil }
        let company = maker.models.first { "\(maker.id):\($0.id)" == pick }?.company ?? maker.company
        return company.flatMap { consent.covers([$0]) ? nil : $0 }
    }

    /// Why the picked one can't answer; nil when it can.
    var trouble: String? {
        guard let pick = active.pick else { return this_mac.missing }
        guard let maker = maker(of: pick) else { return "Its server is gone. Pick another one." }
        if let missing = maker.missing { return "\(maker.name): \(missing)" }
        guard !maker.models.contains(where: { "\(maker.id):\($0.id)" == pick }) else { return nil }
        return "\(active.name ?? pick) isn't there any more. \(maker.name) has \(maker.models.count) others."
    }
}

/// What the person had set up on the page before this one. It decides nothing any more.
enum EarlierSetup {
    private static let seen = "earlierSetupNoticeSeen"

    /// The provider they had picked, by the name it has now. One that xdive had picked for them was never theirs to lose.
    static func provider(in defaults: UserDefaults) -> String? {
        guard !defaults.bool(forKey: seen), !defaults.bool(forKey: "providerPickedForMe"),
              let name = defaults.string(forKey: "provider"), name != "Demo" else { return nil }
        let rows = XdiveDataRegistry.loadVendorsDocument()["vendors"] as? [String: [String: Any]] ?? [:]
        return rows.values.first { ($0["app_names"] as? [String])?.contains(name.lowercased()) == true }?["label"] as? String ?? name
    }

    static func forget(in defaults: UserDefaults) { defaults.set(true, forKey: seen) }

    /// This one is picked now, and what was picked before is history. When that doesn't work, nothing changes.
    @MainActor
    static func replace(with pick: String, in store: VoiceStackStore, _ defaults: UserDefaults) async {
        if await store.update(["thinks_with": pick.isEmpty ? nil : pick]) { forget(in: defaults) }
    }

    /// What became of it, and who answers now.
    static func whatBecame(of provider: String, now: ThinksWith) -> String {
        let answers = now.this_mac.missing == nil ? "\(now.this_mac.name) on this Mac answers you." : "Nobody answers you until you pick a model."
        return provider == "ChatGPT plan"
            ? "xdive can't think with it. \(answers) Your saved keys are still here."
            : "\(answers) To use \(provider), pick one of its models above. Your saved keys are still here."
    }
}

/// Settings > Models: who answers when the person talks to xdive itself, and the servers they added.
struct ThinksWithSection: View {
    @ObservedWhileSeen var state: AppState
    @StateObject private var store: VoiceStackStore
    /// Picked, and on its way to the service.
    @ViewState private var picking: String?
    /// Somebody who doesn't get the person's words yet.
    @ViewState private var asking: Asked?
    @ViewState private var isAdding = false
    @ViewState private var name = ""
    @ViewState private var address = ""
    @ViewState private var key = ""
    /// What they had picked on the page before this one.
    @ViewState private var earlier: String?

    private struct Asked { var pick, name, company: String }
    private static let addsServer = "+"

    init(state: AppState, store: VoiceStackStore? = nil) {
        _state = ObservedWhileSeen(wrappedValue: state)
        _store = StateObject(wrappedValue: store ?? VoiceStackStore())
    }

    private var active: ThinksWith.Picked? { store.thinkers?.active ?? store.snapshot?.active.thinksWith }

    var body: some View {
        SettingsSection(title: "When you talk to xdive") {
            SettingsRow(title: "Thinks with", subtitle: (isAdding ? nil : store.errorMessage) ?? store.thinkers?.trouble, subtitleColor: P.cutaway) {
                if store.errorMessage == AppState.noService || (active == nil && store.errorMessage != nil) {
                    ScreenLookTactileButton(title: "Try again", variant: .secondary) {
                        if case .unreachable = state.status { state.connect() }
                        Task { await load() }
                    }
                } else {
                    ScreenLookDropdown(
                        selection: Binding(get: { picking ?? active?.pick ?? "" }, set: choose),
                        options: options,
                        placeholder: active?.name ?? "",
                        minWidth: 184,
                        maxWidth: 280,
                        popoverMinWidth: 300,
                        accessibilityLabel: "Thinks with"
                    )
                }
            }
            if let earlier, let now = store.thinkers, now.active.pick == nil {
                SettingsRow(title: "You had picked \(earlier) before", subtitle: EarlierSetup.whatBecame(of: earlier, now: now)) {
                    ScreenLookTactileButton(title: "OK", variant: .secondary) { forgetEarlier() }
                }
            }
            ForEach(store.thinkers?.own ?? []) { server in
                SettingsRow(title: server.label, subtitle: server.why ?? (server.is_off == true ? "Turned off" : server.base_url), subtitleColor: server.why == nil ? P.ink3 : P.cutaway) {
                    HStack(spacing: 8) {
                        if server.is_off == true, server.why == nil {
                            ScreenLookTactileButton(title: "Turn on", variant: .secondary) { change { await $0.turnOn(server) } }
                        }
                        ScreenLookTactileButton(symbol: "trash", variant: .destructive, tooltip: "Remove \(server.label)") {
                            change {
                                let words = BigQuestionWords("Remove \(server.label)?", text: server.has_key == true ? "Its key goes from your Keychain, too." : nil, press: "Remove", later: "Keep it", takesAway: true)
                                guard await BigQuestionWindow.ask(words, over: NSApp.keyWindow, thing: { BigQuestionThing.symbol("server.rack") }).answer == .press,
                                      await $0.removeServer(server.id) else { return }
                                if let remaining = $0.thinkers?.own, let account = server.keyToDelete(remaining: remaining) {
                                    KeychainStore.delete(account: account)
                                    state.keySaved()  // the service starts again without it
                                }
                            }
                        }
                    }
                }
            }
            if isAdding {
                SettingsAddForm(canAdd: canAdd, problem: store.errorMessage,
                                cancel: { isAdding = false }, add: addServer) {
                    HStack(spacing: 8) {
                        ScreenLookTextField(placeholder: "Name (e.g. Studio Mac)", text: $name).frame(width: 176)
                        ScreenLookTextField(placeholder: "Address (e.g. http://192.168.1.20:8080/v1)", text: $address, onSubmit: addServer)
                    }
                    ScreenLookTextField(placeholder: "API key (optional)", text: $key, isSecure: true, onSubmit: addServer)
                }
            }
        }
        .task { await load() }
        // A key was saved, so the service started again with it.
        .onChange(of: state.status) { _, now in if now == .connected { Task { await load() } } }
        .confirmationDialog(
            "Think with \(asking?.name ?? "")?",
            isPresented: Binding(get: { asking != nil }, set: { if !$0 { asking = nil } }),
            titleVisibility: .visible,
            presenting: asking
        ) { asked in
            Button("Use \(asked.name)") {
                if state.consent.accepted != nil { state.consent.accept([asked.company]) }
                save(asked.pick)
            }
            Button("Cancel", role: .cancel) {}
        } message: { asked in
            Text(Disclosure.words(to: asked.company))
        }
    }

    private var options: [ScreenLookDropdownOption<String>] {
        // The name is known at once. The list takes as long as the slowest company needs to answer.
        let all = store.thinkers?.options ?? active.map { [ScreenLookDropdownOption(value: $0.pick ?? "", label: $0.name ?? "")] } ?? []
        return all + [ScreenLookDropdownOption(value: Self.addsServer, label: "Your own server…", symbol: "plus", isDividerBefore: true)]
    }

    private func load() async {
        store.authToken = { [weak state] in state?.brain.ownerToken(for: ScreenLayerHostController.daemonURL()) }
        async let now: Void = store.refresh()
        async let everybody: Void = store.refreshThinkers()
        _ = await (now, everybody)
        earlier = EarlierSetup.provider(in: state.defaults)
    }

    private func forgetEarlier() {
        EarlierSetup.forget(in: state.defaults)
        earlier = nil
    }

    private func choose(_ pick: String) {
        if pick == Self.addsServer {
            isAdding = true
        } else if let company = store.thinkers?.asksFor(pick, state.consent) {
            asking = Asked(pick: pick, name: options.first { $0.value == pick }?.label ?? pick, company: company)
        } else {
            save(pick)
        }
    }

    private func save(_ pick: String) {
        picking = pick
        change {
            await EarlierSetup.replace(with: pick, in: $0, state.defaults)
            earlier = EarlierSetup.provider(in: state.defaults)
        }
    }

    private var canAdd: Bool { ![name, address].contains { $0.trimmingCharacters(in: .whitespaces).isEmpty } }

    private func addServer() {
        guard canAdd else { return }
        change {
            let key = key.trimmingCharacters(in: .whitespacesAndNewlines)
            guard await $0.addServer(name: name, address: address, key: key) != nil else { return }
            if !key.isEmpty { state.keySaved() }
            (isAdding, name, address, self.key) = (false, "", "", "")
        }
    }

    /// Whatever changes here can change who gets something, so the app hears it at once.
    private func change(_ work: @escaping (VoiceStackStore) async -> Void) {
        Task {
            await work(store)
            if let goesTo = store.snapshot?.goesTo { state.hear(goesTo: goesTo) }
            picking = nil
        }
    }
}

/// Settings > Models: the keys of the companies whose models can be picked. They stay in the Keychain.
struct APIKeysSection: View {
    @ObservedWhileSeen var state: AppState
    @ViewState private var account = BrainLaunch.keyAccounts.first ?? ""
    @ViewState private var saved: Set<String> = []
    @ViewState private var draft = KeychainDraft()
    @ViewState private var problem: String?
    @ViewState private var isChecking = false
    /// A key nobody could check. Pressed once more, it is saved as it is.
    @ViewState private var unchecked: String?

    var body: some View {
        SettingsSection(title: "API keys") {
            SettingsRow(title: "Company", help: SettingsHelpCatalog.apiKeys) {
                ScreenLookDropdown(
                    selection: $account,
                    options: BrainLaunch.makers.map {
                        ScreenLookDropdownOption(value: $0.account, label: $0.name, subtitle: saved.contains($0.account) ? "Saved" : nil)
                    },
                    minWidth: 184,
                    maxWidth: 236,
                    accessibilityLabel: "Company"
                )
                .onChange(of: account) { (draft, problem, unchecked) = (KeychainDraft(), nil, nil) }
            }
            if saved.contains(account), !draft.replacing {
                SettingsRow(title: "Key", subtitle: problem, subtitleColor: P.hold) {
                    HStack(spacing: 8) {
                        Text("Saved").font(T.caption).foregroundStyle(P.landed)
                        ScreenLookTactileButton(title: "Replace", variant: .secondary) { draft.beginReplacement() }
                    }
                }
            } else {
                SettingsRow(title: "Key", subtitle: problem, subtitleColor: P.cutaway) {
                    HStack(spacing: 8) {
                        ScreenLookTextField(placeholder: "Paste API key", text: $draft.value, isSecure: true) { save() }
                            .frame(minWidth: 96, maxWidth: 190)
                            .accessibilityLabel("Key")
                        ScreenLookTactileButton(title: isChecking ? "Checking…" : unchecked == draft.value ? "Save anyway" : "Save", variant: .primary) { save() }
                            .disabledWhen(!draft.canSave || isChecking)
                    }
                }
            }
        }
        .onAppear { saved = Set(state.savedKeyAccounts()) }
    }

    private func save() {
        guard draft.canSave, !isChecking else { return }
        // Somebody can pick another company or type on while this one is asked, so both are held fast here.
        let (account, pressed) = (account, draft), isAnyway = unchecked == draft.value
        isChecking = true
        Task {
            var key = pressed
            let question = isAnyway ? nil : KeyCheck.request(account: account, key: key.value)
            let verdict = if let question { await KeyCheck.check(question) } else { isAnyway ? KeyCheck.Verdict.valid : .unreachable }
            isChecking = false
            let isStillHere = account == self.account
            if !verdict.saves {
                if isStillHere { (problem, unchecked) = (verdict.message, verdict == .unreachable ? key.value : nil) }
            } else if key.save(using: { KeychainStore.save($0, account: account) }) {
                saved.insert(account)
                if isStillHere { (draft, unchecked, problem) = (KeychainDraft(), nil, verdict == .limited ? verdict.message : nil) }
                state.keySaved()
            } else if isStillHere {
                problem = "Could not save to Keychain. Try again."
            }
        }
    }
}
