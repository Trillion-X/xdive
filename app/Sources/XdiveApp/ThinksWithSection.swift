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
        var base_url: String?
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
        [ScreenLookDropdownOption(value: "", label: this_mac.name, subtitle: this_mac.missing, group: "On this Mac", isEnabled: this_mac.missing == nil)] + makers.flatMap { maker in
            maker.models.isEmpty
                ? [ScreenLookDropdownOption(value: maker.id + ":", label: maker.missing ?? "Has no AI ready", group: maker.name, isEnabled: false)]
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
        guard let pick = active.pick else { return this_mac.missing.map { VoiceEngine.sentence(this_mac.name, $0) } }
        guard let maker = maker(of: pick) else { return "Its server is gone. Pick another one." }
        if let missing = maker.missing { return VoiceEngine.sentence(maker.name, missing) }
        guard !maker.models.contains(where: { "\(maker.id):\($0.id)" == pick }) else { return nil }
        return "\(active.name ?? pick) isn't there any more. Pick another one."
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
    static func replace(with pick: String, in store: VoiceStackStore, _ defaults: UserDefaults) async -> String? {
        let problem = await store.update(["thinks_with": pick.isEmpty ? nil : pick])
        if problem == nil { forget(in: defaults) }
        return problem
    }

    /// What became of it, and who answers now.
    static func whatBecame(of provider: String, now: ThinksWith) -> String {
        let answers = now.this_mac.missing == nil ? "\(now.this_mac.name) on this Mac answers you." : "Nobody answers you until you pick somebody."
        return provider == "ChatGPT plan"
            ? "xdive can't use it. \(answers) Your saved keys are still here."
            : "\(answers) To use \(provider), pick it above. Your saved keys are still here."
    }
}

/// Settings > "Who answers you, and AI keys": who answers when the person talks to xdive itself, and the servers they added.
struct ThinksWithSection: View {
    @ObservedWhileSeen var state: AppState
    @ObservedWhileSeen var store: VoiceStackStore
    /// What they had picked on the page before this one.
    @ViewState private var earlier: String?

    private var active: ThinksWith.Picked? { store.thinkers?.active ?? store.snapshot?.active.thinks_with }

    var body: some View {
        SettingsSection(title: "When you talk to xdive") {
            WhoDoesIt(
                title: "Who answers you",
                verb: "Think",
                gives: .words,
                state: state,
                picked: active.map { $0.pick ?? "" },
                // The name is known at once. The list takes as long as the slowest company needs to answer.
                options: store.thinkers?.options ?? active.map { [ScreenLookDropdownOption(value: $0.pick ?? "", label: $0.name ?? "")] } ?? [],
                placeholder: active?.name ?? "",
                trouble: store.thinkers == nil || store.errorMessage == AppState.noService ? store.errorMessage : store.thinkers?.trouble,
                own: store.thinkers?.own ?? [],
                extra: ("Its key (optional)", true),
                asksFor: { store.thinkers?.asksFor($0, state.consent) },
                load: load,
                pick: { pick in
                    let problem = await EarlierSetup.replace(with: pick, in: store, state.defaults)
                    earlier = EarlierSetup.provider(in: state.defaults)
                    return problem
                },
                add: addServer,
                remove: { server in
                    let removed = store.thinkers?.own.first { $0.id == server }
                    guard await store.removeServer("maker", server) else { return store.errorMessage }
                    if let account = removed?.keyToDelete(remaining: store.thinkers?.own ?? []) {
                        state.deleteSavedKey(account)
                        state.keySaved()
                    }
                    return nil
                },
                turnOn: store.turnOn
            ) {
                if let earlier, let now = store.thinkers, now.active.pick == nil {
                    SettingsRow(title: "You had picked \(earlier) before", subtitle: EarlierSetup.whatBecame(of: earlier, now: now)) {
                        ScreenLookTactileButton(title: "OK", variant: .secondary) { forgetEarlier() }
                    }
                }
            }
        }
        .task { await load() }
        // A key was saved, so the service started again with it.
        .onChange(of: state.status) { _, now in if now == .connected { Task { await load() } } }
        .onChange(of: store.snapshot?.generation) { _, _ in Task { await store.refreshThinkers() } }
    }

    private func load() async {
        if store.errorMessage == AppState.noService, case .unreachable = state.status { state.connect() }
        async let now: Void = store.refresh()
        async let everybody: Void = store.refreshThinkers()
        _ = await (now, everybody)
        earlier = EarlierSetup.provider(in: state.defaults)
    }

    private func forgetEarlier() {
        EarlierSetup.forget(in: state.defaults)
        earlier = nil
    }

    private func addServer(_ name: String, _ address: String, _ key: String) async -> (pick: String?, problem: String?) {
        let problem = await store.addServer(name: name, address: address, key: key)
        if problem == nil, !key.isEmpty { state.keySaved() }
        return (nil, problem)
    }
}

/// Settings > "Who answers you, and AI keys": the keys of the companies whose models can be picked. They stay in the Keychain.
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
        SettingsSection(title: "Keys from AI companies") {
            SettingsRow(title: "Company", help: SettingsHelpCatalog.apiKeys) {
                ScreenLookDropdown(
                    selection: $account,
                    options: BrainLaunch.makers.map {
                        ScreenLookDropdownOption(value: $0.account, label: $0.name, subtitle: saved.contains($0.account) ? "Saved" : nil)
                    },
                    minWidth: SettingsMetrics.listWidth,
                    maxWidth: SettingsMetrics.listWidth,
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
                        ScreenLookTextField(placeholder: "Paste the key", text: $draft.value, isSecure: true) { save() }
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
                problem = "Your Mac didn't save the key. Try again."
            }
        }
    }
}
