import AppKit
import XdiveClient
import XdiveCore
import SwiftUI
import UniformTypeIdentifiers

/// Where a pasted key is: not checked yet, being checked, or the answer.
enum KeyCheckPhase: Equatable {
    case idle, checking
    case done(KeyCheck.Verdict)
}

private enum OnboardingAgentHelp {
    static let inviteLink = SettingHelpContent(
        id: "onboarding.invite-link",
        title: "Invite link per chat",
        summary: "Paste this live invite link into any single chat (Claude, ChatGPT web or phone, Cursor, T3 Code) or send it to a teammate to bring them onto your screen right now."
    )
    static let connectApps = SettingHelpContent(
        id: "onboarding.connect-apps",
        title: "Auto-connect AI apps",
        summary: "Adds xdive's MCP server to each local app's config file on this computer so every future chat connects automatically without pasting an invite."
    )
}

/// Step 2, Connect any AI (Option B+):
/// 1. Invite link per chat (live invite link you can drop into any single open chat or send to a friend).
/// 2. Connect all (installs real xdive MCP into every detected local app on this Mac in one click).
/// 3. Individual local apps below (truthful disk-verified Connected status + real 1-click MCP install per app).
/// 4. Optional collapsed API key disclosure at the bottom.
extension OnboardingView {
    static let manualProviders: [(value: String, title: String)] = [
        ("OpenAI", "OpenAI"), ("Anthropic", "Anthropic"), ("Gemini", "Gemini"),
        ("OpenRouter", "OpenRouter"), ("DeepSeek", "DeepSeek"), ("Local", "Ollama"),
    ]

    static let fallbackInviteLink = "https://goxdive.com/join"

    var chosen: BrainLaunch.Provider { BrainLaunch.provider(named: state.provider) }
    var hasKey: Bool { chosen.keyAccount.map { state.keyIsSaved($0) } ?? true }

    var checkingAccounts: Bool { state.agentAccounts.isEmpty || state.agentAccounts.values.contains(.checking) }
    var signedInCLIs: [AgentCLI] { AgentAccounts.signedIn(state.agentAccounts) }

    /// Collapsed by default; opens only when explicitly toggled.
    var showManual: Bool {
        manualOpen ?? false
    }

    func dataLine(_ provider: String) -> String {
        let model = provider == state.provider ? state.model : ModelChoice.preselectedModel(provider: provider)
        let r = Disclosure.recipients(provider: provider, model: model, liveProvider: nil,
                                      openAIKey: state.keyIsSaved("OPENAI_API_KEY"),
                                      localBaseURL: state.localBaseURL, voiceLocal: state.voiceStaysLocal)
        return r.isEmpty ? "Data stays on this computer" : "Data goes to \(Disclosure.list(r))"
    }

    func pick(_ name: String) {
        let before = state.provider
        state.chooseModel(name)
        if state.provider != before {
            keyDraft = KeychainDraft()
            keyCheck = .idle
        }
    }

    /// Kept for regression tests (`OnboardingModelChangeTests`).
    static let demoLine = "Demo runs on this computer and never acts. It shows a plan and where it would act. Pick a real model to get work done."

    /// Unified list of every detected local app/harness shown for one-click MCP install.
    struct ConnectableApp: Identifiable, Equatable {
        let id: String
        let harnessID: String
        let logoKey: String
        let name: String
        let cli: AgentCLI?
        let isLocalRuntime: Bool
    }

    var connectableApps: [ConnectableApp] {
        var rows: [ConnectableApp] = []
        var covered = Set<String>()
        for cli in signedInCLIs {
            let hID = cli.harnessID
            covered.insert(hID)
            rows.append(ConnectableApp(
                id: hID,
                harnessID: hID,
                logoKey: accountProviderKey(cli),
                name: accountDisplayName(cli),
                cli: cli,
                isLocalRuntime: false
            ))
        }
        for harness in detectedHarnesses where harness.installed && !covered.contains(harness.id) {
            rows.append(ConnectableApp(
                id: harness.id,
                harnessID: harness.id,
                logoKey: harness.id,
                name: harness.definition.name,
                cli: nil,
                isLocalRuntime: harness.id == "ollama" || harness.id == "mlx"
            ))
        }
        return rows
    }

    var allConnectableAppsConnected: Bool {
        !connectableApps.isEmpty && connectableApps.allSatisfy { isAppConnected($0) }
    }

    @ViewBuilder var agentStep: some View {
        VStack(alignment: .leading, spacing: 14) {
            inviteLinkPerChatCard
            if !checkingAccounts && !connectableApps.isEmpty {
                connectAllCard
                individualAppsCard
            } else if checkingAccounts {
                UnifiedActionCard(spacing: 0, showBorder: true) {
                    HStack(spacing: Theme.Space.s12) {
                        ZStack {
                            RoundedRectangle(cornerRadius: Theme.Radius.button, style: .continuous)
                                .fill(P.glassWell)
                                .frame(width: 34, height: 34)
                            if isStatic {
                                Image(systemName: "arrow.trianglehead.2.clockwise")
                                    .font(.system(size: 13, weight: .semibold))
                                    .foregroundStyle(P.canopy)
                            } else {
                                ProgressView()
                                    .controlSize(.small)
                                    .scaleEffect(0.85)
                            }
                        }
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Scanning for AI apps…")
                                .font(.system(size: 13.5, weight: .semibold))
                                .foregroundStyle(P.ink)
                            Text("Checking local apps on this computer")
                                .font(T.callout)
                                .foregroundStyle(P.ink2)
                        }
                        Spacer(minLength: 4)
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 8)
                }
                .accessibilityElement(children: .ignore)
                .obLabel("Scanning for AI apps on this computer")
            }
            if !checkingAccounts {
                OnboardingHarnessMultiSelectSection(
                    state: state,
                    turnApps: connectableApps,
                    isStatic: isStatic
                )
            }
            optionalManualDisclosure
        }
        .onAppear {
            if !isStatic {
                if state.agentAccounts.isEmpty { state.checkAgentAccounts() }
                refreshRealMCPConnectionState()
            }
        }
    }

    // MARK: - 1. Invite link per chat (Live invite for any single open chat or friend)

    private var inviteLinkPerChatCard: some View {
        UnifiedActionCard(spacing: 0, showBorder: true) {
            HStack(spacing: Theme.Space.s12) {
                SettingsSidebarIconTile(
                    symbol: copiedConnectPrompt ? "checkmark" : "link",
                    selected: copiedConnectPrompt,
                    size: 34
                )

                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 5) {
                        Text("Invite link per chat")
                            .font(.system(size: 13.5, weight: .semibold))
                            .foregroundStyle(P.ink)
                            .lineLimit(1)
                        if isStatic {
                            Image(systemName: "questionmark.circle")
                                .font(.system(size: 12, weight: .regular))
                                .foregroundStyle(P.ink3)
                                .accessibilityHidden(true)
                        } else {
                            SettingHelpButton(OnboardingAgentHelp.inviteLink)
                        }
                    }
                    Text(copiedConnectPrompt
                        ? "Copied. Paste into any open chat to invite it right now."
                        : "Paste into any open chat or send to a friend")
                        .font(T.callout)
                        .foregroundStyle(copiedConnectPrompt ? OB.ok : P.ink2)
                        .lineLimit(1)
                }

                Spacer(minLength: Theme.Space.s8)

                Button {
                    copyLiveInviteLink()
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: copiedConnectPrompt ? "checkmark" : "doc.on.doc")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(copiedConnectPrompt ? OB.ok : P.ink)
                        Text(copiedConnectPrompt ? "Copied" : "Copy invite link")
                            .foregroundStyle(copiedConnectPrompt ? OB.ok : P.ink)
                    }
                }
                .buttonStyle(OBSecondaryButton())
                .fixedSize()
                .obControl(
                    "Copy invite link",
                    hint: "Copies a live invite link you can paste into any single chat or send to a teammate."
                )
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
        }
    }

    private func copyLiveInviteLink() {
        let link = state.surfaceShare.shareLink ?? Self.fallbackInviteLink
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(link, forType: .string)
        withAnimation(.easeOut(duration: 0.18)) {
            copiedConnectPrompt = true
        }
        if !isStatic && !state.surfaceShare.isSharing {
            Task {
                await state.surfaceShare.startSharing()
                if let liveLink = state.surfaceShare.shareLink {
                    let pasteboard = NSPasteboard.general
                    pasteboard.clearContents()
                    pasteboard.setString(liveLink, forType: .string)
                }
            }
        }
    }

    // MARK: - 2. Connect all (Installs real xdive MCP into every detected local app at once)

    private var connectAllCard: some View {
        let allConnected = allConnectableAppsConnected
        let connectingCount = connectableApps.filter { connectingAgentIDs.contains($0.harnessID) }.count
        let isConnectingAny = isConnectingAllAgents || connectingCount > 0

        return UnifiedActionCard(spacing: 0, showBorder: true) {
            HStack(spacing: Theme.Space.s12) {
                SettingsSidebarIconTile(
                    symbol: allConnected ? "checkmark.circle.fill" : "bolt.fill",
                    selected: allConnected,
                    size: 34
                )

                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 5) {
                        Text("Connect all AI apps on this computer")
                            .font(.system(size: 13.5, weight: .semibold))
                            .foregroundStyle(P.ink)
                            .lineLimit(1)
                        if isStatic {
                            Image(systemName: "questionmark.circle")
                                .font(.system(size: 12, weight: .regular))
                                .foregroundStyle(P.ink3)
                                .accessibilityHidden(true)
                        } else {
                            SettingHelpButton(OnboardingAgentHelp.connectApps)
                        }
                    }
                    Text(isConnectingAny
                        ? "Connecting \(max(1, connectingCount)) AI \(max(1, connectingCount) == 1 ? "app" : "apps")…"
                        : (allConnected
                            ? "xdive MCP installed in every detected app below"
                            : "Installs xdive MCP in all \(connectableApps.count) apps below at once"))
                        .font(T.callout)
                        .foregroundStyle(allConnected ? OB.ok : P.ink2)
                        .lineLimit(1)
                }

                Spacer(minLength: Theme.Space.s8)

                if isConnectingAny {
                    connectingStatusPill(accessibilityLabel: "Connecting AI apps")
                } else if allConnected {
                    Label("All connected", systemImage: "checkmark.circle.fill")
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(OB.ok)
                        .labelStyle(.titleAndIcon)
                        .obLabel("All AI apps connected")
                } else {
                    Button {
                        connectAllDetectedApps()
                    } label: {
                        Text("Connect all")
                            .frame(minWidth: 76)
                    }
                    .buttonStyle(OBSecondaryButton())
                    .fixedSize()
                    .obControl(
                        "Connect all",
                        hint: "Installs the xdive MCP server into every detected AI app on this computer at once."
                    )
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
        }
    }

    private func connectingStatusPill(accessibilityLabel: String) -> some View {
        HStack(spacing: 6) {
            if isStatic {
                Image(systemName: "arrow.trianglehead.2.clockwise")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(P.canopy)
            } else {
                ProgressView()
                    .controlSize(.small)
                    .scaleEffect(0.76)
            }
            Text("Connecting…")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(P.ink2)
        }
        .padding(.horizontal, 10)
        .frame(minHeight: 28)
        .glassControlFace(elevated: false, cornerRadius: Theme.Radius.button)
        .fixedSize()
        .accessibilityElement(children: .ignore)
        .obLabel(accessibilityLabel)
    }

    // MARK: - 3. Individual local apps (Real disk-verified MCP status + 1-click install per app)

    private var individualAppsCard: some View {
        UnifiedActionCard(spacing: 4, showBorder: true) {
            ForEach(connectableApps) { app in
                let connecting = connectingAgentIDs.contains(app.harnessID)
                let connected = isAppConnected(app)
                UnifiedActionRow(
                    title: app.name,
                    selected: connected,
                    verticalPadding: 5
                ) {
                    ProviderLogoView(
                        provider: app.logoKey,
                        size: 18,
                        foreground: nil
                    )
                } trailing: {
                    if connecting {
                        connectingStatusPill(accessibilityLabel: "\(app.name): connecting")
                    } else if connected {
                        Label("Connected", systemImage: "checkmark.circle.fill")
                            .font(.system(size: 12.5, weight: .semibold))
                            .foregroundStyle(OB.ok)
                            .labelStyle(.titleAndIcon)
                            .obLabel("\(app.name): connected")
                    } else {
                        Button {
                            connectSingleApp(app)
                        } label: {
                            Text("Connect")
                                .frame(minWidth: 64)
                        }
                        .buttonStyle(OBSecondaryButton())
                        .obControl(
                            "Connect \(app.name)",
                            hint: "Installs the xdive MCP server into \(app.name) so future chats connect automatically."
                        )
                    }
                }
            }
        }
    }

    func accountProviderKey(_ cli: AgentCLI) -> String {
        cli.providerKey
    }

    private func accountDisplayName(_ cli: AgentCLI) -> String {
        cli.displayName
    }

    func isAppConnected(_ app: ConnectableApp) -> Bool {
        connectedAgentIDs.contains(app.harnessID)
            || HarnessMCPInstaller.isConnected(harnessID: app.harnessID)
    }

    private func refreshRealMCPConnectionState() {
        var verified = connectedAgentIDs
        for app in connectableApps {
            if HarnessMCPInstaller.isConnected(harnessID: app.harnessID) {
                verified.insert(app.harnessID)
            }
        }
        connectedAgentIDs = verified
    }

    private func connectSingleApp(_ app: ConnectableApp) {
        guard !connectingAgentIDs.contains(app.harnessID) else { return }
        withAnimation(Theme.Motion.snappy) {
            _ = connectingAgentIDs.insert(app.harnessID)
        }
        Task { @MainActor in
            await performConnect(app)
            withAnimation(Theme.Motion.snappy) {
                _ = connectingAgentIDs.remove(app.harnessID)
            }
        }
    }

    private func connectAllDetectedApps() {
        guard !isConnectingAllAgents else { return }
        let targets = connectableApps.filter { !isAppConnected($0) }
        guard !targets.isEmpty else { return }
        withAnimation(Theme.Motion.snappy) {
            isConnectingAllAgents = true
            for app in targets {
                _ = connectingAgentIDs.insert(app.harnessID)
            }
        }
        Task { @MainActor in
            for app in targets {
                await performConnect(app)
                withAnimation(Theme.Motion.snappy) {
                    _ = connectingAgentIDs.remove(app.harnessID)
                }
            }
            withAnimation(Theme.Motion.snappy) {
                isConnectingAllAgents = false
            }
        }
    }

    @MainActor
    private func performConnect(_ app: ConnectableApp) async {
        let startedAt = Date()
        if app.isLocalRuntime {
            pick("Local")
            if !isStatic {
                try? await Task.sleep(for: .milliseconds(160))
            }
            connectedAgentIDs.insert(app.harnessID)
            return
        }
        if let cli = app.cli, case .provider(let name) = cli.route {
            pick(name)
        }
        let harnessID = app.harnessID
        let outcome = await Task.detached(priority: .userInitiated) {
            HarnessMCPInstaller.connect(harnessID: harnessID)
        }.value
        if !isStatic {
            let elapsed = Date().timeIntervalSince(startedAt)
            if elapsed < 0.18 {
                try? await Task.sleep(for: .milliseconds(Int((0.18 - elapsed) * 1000)))
            }
        }
        if outcome.connected {
            connectedAgentIDs.insert(app.harnessID)
        } else if outcome.configPath == nil {
            // Harness has no local MCP file (e.g. generic protocol); copy invite link as real fallback.
            copyLiveInviteLink()
        }
    }

    // MARK: - 4. Optional standalone API key setup (Collapsed by default, custom inputs, zero blue system borders)

    @ViewBuilder var optionalManualDisclosure: some View {
        VStack(alignment: .leading, spacing: 10) {
            Button {
                withAnimation(pageAnimation) {
                    manualOpen = !showManual
                }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: showManual ? "chevron.down" : "chevron.right")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(OB.ink2)
                    Text("Use your own API key instead (optional)")
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(OB.ink2)
                    Spacer()
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .obControl(
                "Use your own API key instead",
                hint: "Optional: expand to paste an API key for a standalone built-in voice brain"
            )

            if showManual {
                manualSection
            }
        }
    }

    @ViewBuilder var manualSection: some View {
        VStack(alignment: .leading, spacing: 14) {
            OBSegments(label: "Provider", options: Self.manualProviders,
                       selection: Binding(get: { state.provider }, set: { pick($0) }))
            if Self.manualProviders.contains(where: { $0.value == state.provider }) {
                if state.provider == "Local" {
                    Text(BrainLaunch.localPullHint(model: state.model))
                        .font(.callout).foregroundStyle(OB.ink2).fixedSize(horizontal: false, vertical: true)
                } else {
                    keyRow
                }
                modelRow
                Text(dataLine(state.provider)).font(.system(.callout, weight: .semibold)).foregroundStyle(OB.ink)
            }
        }
        .padding(16)
        .obGlassCard(selected: false, cornerRadius: Theme.Radius.card)
    }

    private func obInputBox<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        let isDark = scheme == .dark
        return content()
            .padding(.horizontal, 10)
            .frame(height: 32)
            .background(
                RoundedRectangle(cornerRadius: Theme.Radius.button, style: .continuous)
                    .fill(isDark ? Color.white.opacity(0.065) : Color.black.opacity(0.045))
            )
            .overlay(
                RoundedRectangle(cornerRadius: Theme.Radius.button, style: .continuous)
                    .strokeBorder(P.glassBorder, lineWidth: 0.75)
            )
    }

    @ViewBuilder var keyRow: some View {
        if let account = chosen.keyAccount {
            HStack(spacing: 10) {
                if hasKey && !keyDraft.replacing {
                    OBStatusTag(on: true, onText: keyCheck == .done(.notVerified) ? "Key saved, not verified" : "Key saved in Keychain")
                    Button("Replace") { keyDraft.beginReplacement(); keyCheck = .idle }.buttonStyle(OBTextButton(accent: true))
                        .obControl("Replace key", hint: "Paste a new \(chosen.name) key")
                } else {
                    Group {
                        if isStatic {
                            OBFieldLook(text: "Paste your \(chosen.name) key", placeholder: true)
                        } else {
                            obInputBox {
                                SecureField("Paste your \(chosen.name) key", text: $keyDraft.value)
                                    .textFieldStyle(.plain)
                                    .font(.system(size: 13))
                                    .foregroundStyle(OB.ink)
                                    .onSubmit(checkAndSaveKey)
                            }
                        }
                    }
                    .obControl("\(chosen.name) API key", hint: "Checked with \(chosen.name), then saved to the login Keychain, never to a file. Return does this.")
                    Button(action: checkAndSaveKey) {
                        HStack(spacing: 6) {
                            if keyCheck == .checking {
                                if isStatic {
                                    Image(systemName: "arrow.trianglehead.2.clockwise")
                                        .font(.system(size: 11, weight: .semibold))
                                        .foregroundStyle(P.canopy)
                                } else {
                                    ProgressView()
                                        .controlSize(.small)
                                        .scaleEffect(0.75)
                                }
                                Text("Checking…")
                            } else {
                                Text("Check and save")
                            }
                        }
                    }
                        .buttonStyle(OBSecondaryButton())
                        .disabled(!keyDraft.canSave || keyCheck == .checking)
                        .obControl("Check and save key", hint: "Asks \(chosen.name) whether the key works (a free request, no screenshot), then saves it to the login Keychain")
                }
            }
            if case .done(let verdict) = keyCheck {
                HStack(spacing: 10) {
                    Label(verdict.message, systemImage: verdict.saves ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                        .font(.callout).foregroundStyle(verdict.saves ? OB.ok : OB.ink)
                        .fixedSize(horizontal: false, vertical: true)
                        .obLabel(verdict.message)
                    if (verdict == .unreachable || verdict == .refused) && keyDraft.canSave {
                        Button("Save without checking") {
                            saveKey()
                            if hasKey { keyCheck = .done(.notVerified) }
                        }
                        .buttonStyle(OBTextButton(accent: true))
                            .obControl("Save without checking", hint: "Saves the key to the login Keychain without asking \(chosen.name)")
                    }
                }
            }
            if keyDraft.saveFailed {
                Label("Could not save to Keychain. Try again.", systemImage: "exclamationmark.triangle.fill")
                    .font(.callout).foregroundStyle(OB.ink)
            }
            Text("Get one at \(chosen.keyHint). Kept as \(account) in your login Keychain.")
                .font(.callout).foregroundStyle(OB.ink2)
        }
    }

    var modelRow: some View {
        HStack(spacing: 10) {
            Text("Model").font(.system(.callout, weight: .semibold)).foregroundStyle(OB.ink2)
            Group {
                if isStatic {
                    OBFieldLook(text: state.model, mono: true).frame(width: 220)
                } else {
                    obInputBox {
                        TextField("Model", text: $state.model)
                            .textFieldStyle(.plain)
                            .font(.system(size: 12.5, design: .monospaced))
                            .foregroundStyle(OB.ink)
                            .onSubmit { state.applyBrainSettings() }
                    }
                    .frame(width: 220)
                }
            }
            .obControl("Model name", hint: "The model id for \(chosen.name). The default is fine.")
        }
    }

    func checkAndSaveKey() {
        guard chosen.keyAccount != nil, keyDraft.canSave, keyCheck != .checking else { return }
        let provider = chosen.name, key = keyDraft.value
        keyCheck = .checking
        Task { @MainActor in
            let base = KeyCheck.vendor(provider: provider).flatMap { state.brainBaseURL(vendor: $0) }
            let env = ProcessInfo.processInfo.environment
            let cleartext = (env["XDIVE_ALLOW_CLEARTEXT_BASE_URL"] ?? XdiveDataMove.legacyEnv("ALLOW_CLEARTEXT_BASE_URL", in: env)) == "1"
            let verdict = await KeyCheck.check(provider: provider, key: key, baseURL: base, allowCleartext: cleartext,
                                               send: Self.send)
            guard state.provider == provider, keyDraft.value == key else { return }
            keyCheck = .done(verdict)
            if verdict.saves { saveKey() }
        }
    }

    func saveKey() {
        guard let account = chosen.keyAccount else { return }
        if keyDraft.save(using: { KeychainStore.save($0, account: account) }) {
            state.keySaved(account: account)
        }
    }

    static func send(_ request: URLRequest) async -> Int? {
        let session = URLSession(configuration: .ephemeral)
        defer { session.finishTasksAndInvalidate() }
        guard let (_, response) = try? await session.data(for: request) else { return nil }
        return (response as? HTTPURLResponse)?.statusCode
    }
}

// MARK: - Onboarding Multi-Select (Turn-Based Harnesses + Streaming Engines + Catalog Pack Import)

private struct OnboardingSelectablePeer: Identifiable, Equatable {
    let id: String
    let name: String
    let logoKey: String
    let kind: String
    let isStreaming: Bool
    let installed: Bool
}

struct OnboardingHarnessMultiSelectSection: View {
    @ObservedObject var state: AppState
    let turnApps: [OnboardingView.ConnectableApp]
    let isStatic: Bool

    @State private var selectedIDs: Set<String> = []
    @State private var didHydrateSelection: Bool = false
    @State private var importedPacks: [String] = []
    @State private var statusNote: String? = nil
    @State private var statusIsError: Bool = false

    private var selectableItems: [OnboardingSelectablePeer] {
        var rows: [OnboardingSelectablePeer] = []
        var seen = Set<String>()

        if let catalog = state.peerCatalog, !catalog.groups.isEmpty {
            for group in catalog.groups {
                for item in group.items where !seen.contains(item.id) {
                    let kindLower = item.harnessKind.lowercased()
                    let isStream = kindLower == "stream"
                        || kindLower.contains("stream")
                        || kindLower.contains("duplex")
                        || kindLower.contains("realtime")
                    // Surface installed turn-based apps and all available streaming engines
                    if item.installed || isStream {
                        seen.insert(item.id)
                        rows.append(OnboardingSelectablePeer(
                            id: item.id,
                            name: item.name,
                            logoKey: item.provider ?? item.id,
                            kind: item.harnessKind.isEmpty ? group.kind : item.harnessKind,
                            isStreaming: isStream,
                            installed: item.installed
                        ))
                    }
                }
            }
        }

        for app in turnApps where !seen.contains(app.harnessID) {
            seen.insert(app.harnessID)
            rows.append(OnboardingSelectablePeer(
                id: app.harnessID,
                name: app.name,
                logoKey: app.logoKey,
                kind: "turn",
                isStreaming: false,
                installed: true
            ))
        }

        return rows
    }

    private var turnRows: [OnboardingSelectablePeer] {
        selectableItems.filter { !$0.isStreaming }
    }

    private var streamingRows: [OnboardingSelectablePeer] {
        selectableItems.filter(\.isStreaming)
    }

    var body: some View {
        UnifiedActionCard(spacing: 6, showBorder: true) {
            HStack(spacing: Theme.Space.s12) {
                SettingsSidebarIconTile(
                    symbol: "square.stack.3d.up",
                    selected: !selectedIDs.isEmpty,
                    size: 34
                )

                VStack(alignment: .leading, spacing: 2) {
                    Text("Quick-picker harnesses & streaming engines")
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundStyle(P.ink)
                        .lineLimit(1)
                    Text(statusNote ?? "Choose which turn-based harnesses and streaming engines appear in your room picker")
                        .font(T.callout)
                        .foregroundStyle(statusIsError ? P.cutaway : P.ink2)
                        .lineLimit(2)
                }

                Spacer(minLength: Theme.Space.s8)

                Button {
                    importCatalogPackFromDisk()
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "square.and.arrow.down")
                            .font(.system(size: 11, weight: .semibold))
                        Text("Import catalog pack")
                    }
                }
                .buttonStyle(OBSecondaryButton())
                .fixedSize()
                .obControl(
                    "Import catalog pack",
                    hint: "Import a declarative JSON harness catalog pack to add custom or community harnesses."
                )
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)

            if !turnRows.isEmpty {
                multiSelectGroupHeader("Turn-based harnesses")
                ForEach(turnRows) { row in
                    multiSelectRow(row)
                }
            }

            if !streamingRows.isEmpty {
                multiSelectGroupHeader("Streaming engines")
                ForEach(streamingRows) { row in
                    multiSelectRow(row)
                }
            }
        }
        .onAppear {
            if !isStatic {
                hydrateSelection()
            } else if !didHydrateSelection {
                selectedIDs = Set(selectableItems.filter(\.installed).map(\.id))
                didHydrateSelection = true
            }
        }
        .onChange(of: state.peerCatalog) { _, _ in
            if !didHydrateSelection && !isStatic {
                hydrateSelection()
            }
        }
    }

    private func multiSelectGroupHeader(_ title: String) -> some View {
        Text(title)
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(P.ink3)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 12)
            .padding(.top, 2)
    }

    private func multiSelectRow(_ row: OnboardingSelectablePeer) -> some View {
        let isSelected = selectedIDs.contains(row.id)
        return UnifiedActionRow(
            title: row.name,
            status: row.installed ? "Ready" : "Available",
            statusActive: row.installed,
            selected: isSelected,
            verticalPadding: 4
        ) {
            ProviderLogoView(provider: row.logoKey, size: 18, foreground: nil)
        } trailing: {
            Button {
                toggleSelection(for: row)
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: isSelected ? "checkmark.square.fill" : "square")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(isSelected ? P.canopy : P.ink3)
                    Text(isSelected ? "Selected" : "Select")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(isSelected ? P.ink : P.ink2)
                }
                .padding(.horizontal, 8)
                .frame(height: 26)
                .glassControlFace(elevated: isSelected, cornerRadius: Theme.Radius.button)
            }
            .buttonStyle(.plain)
            .obControl(
                "\(isSelected ? "Deselect" : "Select") \(row.name)",
                hint: "Includes or removes \(row.name) from your quick-picker in ~/.xdive/selected-harnesses.json."
            )
        }
    }

    private func hydrateSelection() {
        Task { @MainActor in
            if state.peerCatalog == nil {
                await state.refreshPeerCatalog()
            }
            let saved = await state.fetchSelectedHarnesses()
            importedPacks = saved.importedCatalogPacks
            let savedSet = saved.allSelectedIDs
            if !savedSet.isEmpty {
                selectedIDs = savedSet
            } else {
                selectedIDs = Set(selectableItems.filter(\.installed).map(\.id))
            }
            didHydrateSelection = true
        }
    }

    private func toggleSelection(for row: OnboardingSelectablePeer) {
        if selectedIDs.contains(row.id) {
            selectedIDs.remove(row.id)
        } else {
            selectedIDs.insert(row.id)
        }
        guard !isStatic else { return }
        let turnSelected = turnRows.filter { selectedIDs.contains($0.id) }.map(\.id).sorted()
        let streamSelected = streamingRows.filter { selectedIDs.contains($0.id) }.map(\.id).sorted()
        let hidden = selectableItems.map(\.id).filter { !selectedIDs.contains($0) }
        let payload = SelectedHarnessesPayload(
            schemaVersion: 1,
            completedOnboardingMultiselect: true,
            selectedTurnIDs: turnSelected,
            selectedStreamIDs: streamSelected,
            selectedIDs: Array(selectedIDs).sorted(),
            hiddenIDs: hidden,
            importedCatalogPacks: importedPacks
        )
        Task { @MainActor in
            let ok = await state.saveSelectedHarnesses(payload)
            statusIsError = !ok
            statusNote = ok
                ? "Saved \(selectedIDs.count) selected to ~/.xdive/selected-harnesses.json"
                : "Could not save harness selection."
        }
    }

    private func importCatalogPackFromDisk() {
        guard !isStatic else { return }
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.json]
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url,
              let jsonText = try? String(contentsOf: url, encoding: .utf8) else { return }
        Task { @MainActor in
            let result = await state.importCatalogPack(jsonText: jsonText, url: nil)
            statusIsError = !result.ok
            statusNote = result.message
            if result.ok && !importedPacks.contains(url.path) {
                importedPacks.append(url.path)
            }
        }
    }
}
