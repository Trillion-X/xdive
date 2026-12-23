import SwiftUI
#if os(iOS)
import UIKit
#endif

/// Custom open-DATA setup sheet for standalone on-device phone control.
/// Strictly uses custom `Button` + `ScrollView` + `VStack` + `XdiveLookTokens`
/// with zero banned stock controls, zero hardcoded vendor strings, and zero inline color/font literals.
public struct PhoneControlSetupSheet: View {
    @Environment(\.xdiveLook) private var look
    @ObservedObject public var session: PhoneControlSession
    public var onDismiss: () -> Void

    @ViewState private var endpointURL: String = ""
    @ViewState private var modelID: String = ""
    @ViewState private var coordinateMode: String = "normalized1000"
    @ViewState private var requiresAPIKey: Bool = false
    @ViewState private var apiKeyDraft: String = ""
    @ViewState private var testStatusText: String?
    @ViewState private var testStatusIsError: Bool = false
    @ViewState private var isTestingModel: Bool = false

    public init(session: PhoneControlSession, onDismiss: @escaping () -> Void) {
        self.session = session
        self.onDismiss = onDismiss
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: look.spacingMD) {
            HStack {
                Text("Phone Control Settings")
                    .font(look.font(.title))
                    .foregroundStyle(look.inkColor)
                Spacer()
                Button(action: onDismiss) {
                    Text("Done")
                        .font(look.font(.callout, weight: .semibold))
                        .foregroundStyle(look.inkColor)
                        .padding(.horizontal, 12)
                        .frame(minHeight: 34)
                        .background(look.surfaceRaisedColor, in: Capsule())
                }
                .buttonStyle(.plain)
            }

            ScrollView {
                VStack(alignment: .leading, spacing: look.spacingLG) {
                    directTunnelPairingSection
                    tunnelSection
                    modelSection
                    runnerSection
                    if !session.recentLog.isEmpty {
                        logSection
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.bottom, look.spacingLG)
            }
        }
        .padding(look.spacingLG)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(look.backgroundColor.ignoresSafeArea())
        .onAppear {
            endpointURL = session.modelProfile.endpointURL
            modelID = session.modelProfile.modelID
            coordinateMode = session.modelProfile.coordinateMode
            requiresAPIKey = session.modelProfile.requiresAPIKey
            Task { await session.refreshStatus() }
        }
    }

    private var directTunnelPairingSection: some View {
        sectionCard(title: "1. iPhone Permission") {
            HStack(spacing: look.spacingSM) {
                Circle()
                    .fill(session.isDeviceHubPaired ? look.successColor : (session.isPairingDeviceHub ? look.warningColor : look.inkSecondaryColor))
                    .frame(width: 9, height: 9)
                Text(session.isDeviceHubPaired ? "Ready" : (session.isPairingDeviceHub ? "Waiting for 6-digit code" : "Not turned on"))
                    .font(look.font(.callout, weight: .medium))
                    .foregroundStyle(look.inkColor)
                Spacer()
            }

            Text("One-time permission so xDive can open apps, tap, and scroll on your phone without a Mac.")
                .font(look.font(.caption))
                .foregroundStyle(look.inkSecondaryColor)

            if session.isPairingDeviceHub, let code = session.activePairingCode, !code.isEmpty {
                HStack(spacing: look.spacingSM) {
                    Text(code)
                        .font(look.font(.title))
                        .foregroundStyle(look.inkColor)
                    Spacer()
                    #if os(iOS)
                    Button {
                        UIPasteboard.general.string = code.replacingOccurrences(of: " ", with: "")
                    } label: {
                        Text("Copy")
                            .font(look.font(.caption, weight: .semibold))
                            .foregroundStyle(look.inkOnAccentColor)
                            .padding(.horizontal, 12)
                            .frame(minHeight: 34)
                            .background(look.brandAccentColor, in: Capsule())
                    }
                    .buttonStyle(.plain)
                    #endif
                }
                .padding(look.spacingSM)
                .background(look.surfaceRaisedColor, in: RoundedRectangle(cornerRadius: look.radiusControl, style: .continuous))
            }

            HStack(spacing: look.spacingSM) {
                Button {
                    if session.isPairingDeviceHub {
                        session.cancelZeroOverlayPairing()
                    } else {
                        Task { await session.startZeroOverlayPairing() }
                    }
                } label: {
                    Text(session.isPairingDeviceHub ? "Cancel" : (session.isDeviceHubPaired ? "Reconnect Permission" : "Turn On Phone Control"))
                        .font(look.font(.headline))
                        .foregroundStyle(look.inkOnAccentColor)
                        .frame(maxWidth: .infinity, minHeight: look.minTapTarget)
                        .background(look.brandAccentColor, in: RoundedRectangle(cornerRadius: look.radiusControl, style: .continuous))
                }
                .buttonStyle(.plain)

                if session.isDeviceHubPaired {
                    Button {
                        session.unpairZeroOverlay()
                    } label: {
                        Text("Unpair")
                            .font(look.font(.callout, weight: .semibold))
                            .foregroundStyle(look.dangerColor)
                            .padding(.horizontal, 14)
                            .frame(minHeight: look.minTapTarget)
                            .background(look.surfaceRaisedColor, in: RoundedRectangle(cornerRadius: look.radiusControl, style: .continuous))
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    private var runnerSection: some View {
        sectionCard(title: "4. Legacy Local Runner Fallback (127.0.0.1:8200)") {
            HStack(spacing: look.spacingSM) {
                Circle()
                    .fill(session.runnerReachable ? (session.isRunnerPaired ? look.successColor : look.warningColor) : look.dangerColor)
                    .frame(width: 9, height: 9)
                Text(session.runnerStatusText)
                    .font(look.font(.callout, weight: .medium))
                    .foregroundStyle(look.inkColor)
                Spacer()
                Button {
                    Task { await session.refreshStatus() }
                } label: {
                    Text("Refresh")
                        .font(look.font(.caption, weight: .semibold))
                        .foregroundStyle(look.inkColor)
                        .padding(.horizontal, 10)
                        .frame(minHeight: 32)
                        .background(look.surfaceRaisedColor, in: Capsule())
                }
                .buttonStyle(.plain)
            }

            if let deviceID = session.runnerDeviceID, !deviceID.isEmpty {
                Text("Device ID: \(deviceID)")
                    .font(look.font(.mono))
                    .foregroundStyle(look.inkSecondaryColor)
            }

            HStack(spacing: look.spacingSM) {
                Button {
                    Task { await session.pairRunner() }
                } label: {
                    Text(session.isRunnerPaired ? "Re-Pair Runner" : "Pair This iPhone")
                        .font(look.font(.headline))
                        .foregroundStyle(look.inkOnAccentColor)
                        .frame(maxWidth: .infinity, minHeight: look.minTapTarget)
                        .background(look.brandAccentColor, in: RoundedRectangle(cornerRadius: look.radiusControl, style: .continuous))
                }
                .buttonStyle(.plain)

                if session.isRunnerPaired {
                    Button {
                        session.unpairRunner()
                    } label: {
                        Text("Unpair")
                            .font(look.font(.callout, weight: .semibold))
                            .foregroundStyle(look.dangerColor)
                            .padding(.horizontal, 14)
                            .frame(minHeight: look.minTapTarget)
                            .background(look.surfaceRaisedColor, in: RoundedRectangle(cornerRadius: look.radiusControl, style: .continuous))
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    private var tunnelSection: some View {
        sectionCard(title: "2. Embedded Local Packet Tunnel") {
            HStack(spacing: look.spacingSM) {
                Circle()
                    .fill(session.isTunnelConnected ? look.successColor : look.inkSecondaryColor)
                    .frame(width: 9, height: 9)
                Text("Tunnel: \(session.tunnelStatus)")
                    .font(look.font(.callout, weight: .medium))
                    .foregroundStyle(look.inkColor)
                Spacer()
            }

            Text("Routes local loopback traffic (10.7.1.1 <-> 10.7.0.1) strictly on-device with no external VPN server.")
                .font(look.font(.caption))
                .foregroundStyle(look.inkSecondaryColor)

            Button {
                if session.isTunnelConnected {
                    session.disconnectTunnel()
                } else {
                    Task { await session.connectTunnel() }
                }
            } label: {
                Text(session.isTunnelConnected ? "Disconnect Local Tunnel" : "Connect Local Tunnel")
                    .font(look.font(.headline))
                    .foregroundStyle(session.isTunnelConnected ? look.inkColor : look.inkOnAccentColor)
                    .frame(maxWidth: .infinity, minHeight: look.minTapTarget)
                    .background(
                        session.isTunnelConnected ? look.surfaceRaisedColor : look.brandAccentColor,
                        in: RoundedRectangle(cornerRadius: look.radiusControl, style: .continuous)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: look.radiusControl, style: .continuous)
                            .stroke(look.hairlineColor, lineWidth: session.isTunnelConnected ? 1 : 0)
                    )
            }
            .buttonStyle(.plain)
        }
    }

    private var modelSection: some View {
        sectionCard(title: "3. AI Vision Model (Zero API Key)") {
            HStack(spacing: look.spacingSM) {
                brainModeChip(mode: .onDeviceLocal, label: "On-Device (Free)")
                brainModeChip(mode: .remoteEndpoint, label: "Self-Hosted / API")
            }

            if session.brainMode == .onDeviceLocal {
                onDeviceModelPickerBody
            } else {
                remoteEndpointModelBody
            }
        }
    }

    private func brainModeChip(mode: PhoneBrainMode, label: String) -> some View {
        let selected = session.brainMode == mode
        return Button {
            session.setBrainMode(mode)
        } label: {
            Text(label)
                .font(look.font(.caption, weight: .semibold))
                .foregroundStyle(selected ? look.inkOnAccentColor : look.inkColor)
                .frame(maxWidth: .infinity, minHeight: 40)
                .background(
                    selected ? look.brandAccentColor : look.surfaceRaisedColor,
                    in: RoundedRectangle(cornerRadius: look.radiusControl, style: .continuous)
                )
        }
        .buttonStyle(.plain)
    }

    private var onDeviceModelPickerBody: some View {
        let store = session.localModelStore
        return VStack(alignment: .leading, spacing: look.spacingSM) {
            Text("Runs 100% locally on your iPhone GPU. No API key, no account, works offline.")
                .font(look.font(.caption))
                .foregroundStyle(look.inkSecondaryColor)

            ForEach(store.catalog) { item in
                let isSelected = store.selectedModelID == item.id
                let isInstalled = store.isDownloaded(item.id)
                let isDownloading = store.downloadingModelID == item.id

                VStack(alignment: .leading, spacing: 6) {
                    HStack(alignment: .firstTextBaseline) {
                        Text(item.displayName)
                            .font(look.font(.callout, weight: .semibold))
                            .foregroundStyle(look.inkColor)
                        Spacer()
                        Text(item.approxSizeLabel)
                            .font(look.font(.micro))
                            .foregroundStyle(look.inkSecondaryColor)
                    }

                    Text(item.subtitle)
                        .font(look.font(.caption))
                        .foregroundStyle(look.inkSecondaryColor)

                    if isDownloading {
                        let pct = Int((store.downloadProgress * 100.0).rounded())
                        VStack(alignment: .leading, spacing: 4) {
                            GeometryReader { geo in
                                ZStack(alignment: .leading) {
                                    RoundedRectangle(cornerRadius: 4, style: .continuous)
                                        .fill(look.surfaceColor)
                                        .frame(height: 6)
                                    RoundedRectangle(cornerRadius: 4, style: .continuous)
                                        .fill(look.brandAccentColor)
                                        .frame(width: max(8, geo.size.width * store.downloadProgress), height: 6)
                                }
                            }
                            .frame(height: 6)

                            HStack {
                                Text("\(store.downloadStatusText ?? "Downloading…") (\(pct)%)")
                                    .font(look.font(.micro))
                                    .foregroundStyle(look.inkSecondaryColor)
                                Spacer()
                                Button {
                                    store.cancelDownload()
                                } label: {
                                    Text("Cancel")
                                        .font(look.font(.micro, weight: .semibold))
                                        .foregroundStyle(look.dangerColor)
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    } else {
                        HStack(spacing: look.spacingSM) {
                            if isInstalled {
                                Button {
                                    store.selectModel(item.id)
                                    session.setBrainMode(.onDeviceLocal)
                                } label: {
                                    Text(isSelected ? "Active On-Device" : "Use This Model")
                                        .font(look.font(.caption, weight: .semibold))
                                        .foregroundStyle(isSelected ? look.inkOnAccentColor : look.inkColor)
                                        .frame(maxWidth: .infinity, minHeight: 38)
                                        .background(
                                            isSelected ? look.successColor : look.surfaceColor,
                                            in: RoundedRectangle(cornerRadius: look.radiusControl, style: .continuous)
                                        )
                                }
                                .buttonStyle(.plain)

                                Button {
                                    store.deleteModel(item)
                                } label: {
                                    Text("Delete")
                                        .font(look.font(.caption, weight: .semibold))
                                        .foregroundStyle(look.dangerColor)
                                        .padding(.horizontal, 12)
                                        .frame(minHeight: 38)
                                        .background(look.surfaceColor, in: RoundedRectangle(cornerRadius: look.radiusControl, style: .continuous))
                                }
                                .buttonStyle(.plain)
                            } else {
                                Button {
                                    store.download(item)
                                } label: {
                                    Text("Download (\(item.approxSizeLabel))")
                                        .font(look.font(.caption, weight: .semibold))
                                        .foregroundStyle(look.inkOnAccentColor)
                                        .frame(maxWidth: .infinity, minHeight: 38)
                                        .background(look.brandAccentColor, in: RoundedRectangle(cornerRadius: look.radiusControl, style: .continuous))
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                }
                .padding(look.spacingSM)
                .background(look.surfaceRaisedColor, in: RoundedRectangle(cornerRadius: look.radiusControl, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: look.radiusControl, style: .continuous)
                        .stroke(isSelected && isInstalled ? look.successColor.opacity(0.7) : look.hairlineColor, lineWidth: 1)
                )
            }

            if let err = store.downloadErrorText, !err.isEmpty {
                Text(err)
                    .font(look.font(.caption))
                    .foregroundStyle(look.dangerColor)
            } else if let status = store.downloadStatusText, store.downloadingModelID == nil, !status.isEmpty {
                Text(status)
                    .font(look.font(.caption))
                    .foregroundStyle(look.successColor)
            }
        }
    }

    private var remoteEndpointModelBody: some View {
        VStack(alignment: .leading, spacing: look.spacingSM) {
            Text("Connect your own Mac or self-hosted server (no API key needed) or bring your own compatible endpoint.")
                .font(look.font(.caption))
                .foregroundStyle(look.inkSecondaryColor)

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: look.spacingSM) {
                    ForEach(PhoneModelProfile.starterProfiles) { preset in
                        let selected = endpointURL == preset.endpointURL && modelID == preset.modelID
                        Button {
                            endpointURL = preset.endpointURL
                            modelID = preset.modelID
                            coordinateMode = preset.coordinateMode
                            requiresAPIKey = preset.requiresAPIKey
                            testStatusText = nil
                        } label: {
                            Text(preset.displayName)
                                .font(look.font(.micro))
                                .foregroundStyle(selected ? look.inkOnAccentColor : look.inkColor)
                                .padding(.horizontal, 10)
                                .frame(minHeight: 34)
                                .background(
                                    selected ? look.brandAccentColor : look.surfaceRaisedColor,
                                    in: Capsule()
                                )
                        }
                        .buttonStyle(.plain)
                    }
                }
            }

            VStack(alignment: .leading, spacing: 4) {
                Text("Endpoint URL")
                    .font(look.font(.caption, weight: .semibold))
                    .foregroundStyle(look.inkSecondaryColor)
                TextField("http://<mac-or-server>:8080/v1/chat/completions", text: $endpointURL)
                    .font(look.font(.mono))
                    .foregroundStyle(look.inkColor)
                    .autocorrectionDisabled()
                    #if os(iOS)
                    .textInputAutocapitalization(.never)
                    #endif
                    .padding(.horizontal, 12)
                    .frame(minHeight: look.minTapTarget)
                    .background(look.surfaceRaisedColor, in: RoundedRectangle(cornerRadius: look.radiusControl, style: .continuous))
            }

            VStack(alignment: .leading, spacing: 4) {
                Text("Model ID")
                    .font(look.font(.caption, weight: .semibold))
                    .foregroundStyle(look.inkSecondaryColor)
                TextField("model-name", text: $modelID)
                    .font(look.font(.mono))
                    .foregroundStyle(look.inkColor)
                    .autocorrectionDisabled()
                    #if os(iOS)
                    .textInputAutocapitalization(.never)
                    #endif
                    .padding(.horizontal, 12)
                    .frame(minHeight: look.minTapTarget)
                    .background(look.surfaceRaisedColor, in: RoundedRectangle(cornerRadius: look.radiusControl, style: .continuous))
            }

            VStack(alignment: .leading, spacing: 4) {
                Text("Tap Coordinates")
                    .font(look.font(.caption, weight: .semibold))
                    .foregroundStyle(look.inkSecondaryColor)
                HStack(spacing: look.spacingSM) {
                    coordinateChip(id: "normalized1000", label: "0-1000 Normalized")
                    coordinateChip(id: "points", label: "Screen Points")
                }
            }

            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text("API Key (Optional for Self-Hosted Servers)")
                        .font(look.font(.caption, weight: .semibold))
                        .foregroundStyle(look.inkSecondaryColor)
                    Spacer()
                    Text(session.hasAPIKey ? "Saved" : (requiresAPIKey ? "Required" : "Optional"))
                        .font(look.font(.micro))
                        .foregroundStyle(session.hasAPIKey ? look.successColor : look.inkSecondaryColor)
                }
                HStack(spacing: look.spacingSM) {
                    SecureField(session.hasAPIKey ? "Saved in Keychain (paste to replace)" : "Leave blank for local server", text: $apiKeyDraft)
                        .font(look.font(.mono))
                        .foregroundStyle(look.inkColor)
                        .autocorrectionDisabled()
                        #if os(iOS)
                        .textInputAutocapitalization(.never)
                        #endif
                        .padding(.horizontal, 12)
                        .frame(minHeight: look.minTapTarget)
                        .background(look.surfaceRaisedColor, in: RoundedRectangle(cornerRadius: look.radiusControl, style: .continuous))

                    #if os(iOS)
                    Button {
                        if let clip = UIPasteboard.general.string?.trimmingCharacters(in: .whitespacesAndNewlines),
                           !clip.isEmpty {
                            apiKeyDraft = clip
                            testStatusText = "Pasted key from clipboard. Tap Save or Test."
                            testStatusIsError = false
                        }
                    } label: {
                        Text("Paste")
                            .font(look.font(.callout, weight: .semibold))
                            .foregroundStyle(look.inkColor)
                            .padding(.horizontal, 12)
                            .frame(minHeight: look.minTapTarget)
                            .background(look.surfaceRaisedColor, in: RoundedRectangle(cornerRadius: look.radiusControl, style: .continuous))
                    }
                    .buttonStyle(.plain)
                    #endif
                }
            }

            HStack(spacing: look.spacingSM) {
                Button {
                    saveProfileAndKey()
                } label: {
                    Text("Save Endpoint")
                        .font(look.font(.headline))
                        .foregroundStyle(look.inkOnAccentColor)
                        .frame(maxWidth: .infinity, minHeight: look.minTapTarget)
                        .background(look.brandAccentColor, in: RoundedRectangle(cornerRadius: look.radiusControl, style: .continuous))
                }
                .buttonStyle(.plain)

                Button {
                    runConnectionTest()
                } label: {
                    Text(isTestingModel ? "Testing..." : "Test")
                        .font(look.font(.headline))
                        .foregroundStyle(look.inkColor)
                        .padding(.horizontal, 16)
                        .frame(minHeight: look.minTapTarget)
                        .background(look.surfaceRaisedColor, in: RoundedRectangle(cornerRadius: look.radiusControl, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: look.radiusControl, style: .continuous)
                                .stroke(look.hairlineColor, lineWidth: 1)
                        )
                }
                .buttonStyle(.plain)
                .disabled(isTestingModel)
            }

            if session.hasAPIKey {
                Button {
                    session.clearAPIKey()
                    apiKeyDraft = ""
                    testStatusText = "Key removed from Keychain."
                    testStatusIsError = false
                } label: {
                    Text("Remove Saved Key")
                        .font(look.font(.caption, weight: .semibold))
                        .foregroundStyle(look.dangerColor)
                }
                .buttonStyle(.plain)
            }

            if let testStatusText {
                Text(testStatusText)
                    .font(look.font(.caption))
                    .foregroundStyle(testStatusIsError ? look.dangerColor : look.successColor)
            }
        }
    }

    private var logSection: some View {
        sectionCard(title: "Recent Activity") {
            VStack(alignment: .leading, spacing: 4) {
                ForEach(Array(session.recentLog.suffix(12).enumerated()), id: \.offset) { _, line in
                    Text(line)
                        .font(look.font(.mono))
                        .foregroundStyle(look.inkSecondaryColor)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    private func coordinateChip(id: String, label: String) -> some View {
        let selected = coordinateMode == id
        return Button {
            coordinateMode = id
        } label: {
            Text(label)
                .font(look.font(.caption, weight: .semibold))
                .foregroundStyle(selected ? look.inkOnAccentColor : look.inkColor)
                .frame(maxWidth: .infinity, minHeight: 38)
                .background(
                    selected ? look.brandAccentColor : look.surfaceRaisedColor,
                    in: RoundedRectangle(cornerRadius: look.radiusControl, style: .continuous)
                )
        }
        .buttonStyle(.plain)
    }

    private func sectionCard<Content: View>(title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: look.spacingSM) {
            Text(title)
                .font(look.font(.headline))
                .foregroundStyle(look.inkColor)
            content()
        }
        .padding(look.spacingMD)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(look.surfaceColor, in: RoundedRectangle(cornerRadius: look.radiusOuter, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: look.radiusOuter, style: .continuous)
                .stroke(look.hairlineColor, lineWidth: 1)
        )
    }

    private func currentDraftProfile() -> PhoneModelProfile {
        PhoneModelProfile(
            id: "custom-active",
            displayName: modelID.isEmpty ? "Custom Model" : modelID,
            endpointURL: endpointURL.trimmingCharacters(in: .whitespacesAndNewlines),
            modelID: modelID.trimmingCharacters(in: .whitespacesAndNewlines),
            coordinateMode: coordinateMode,
            sendsScreenshot: true,
            timeoutSeconds: 30,
            keychainKey: session.modelProfile.keychainKey,
            requiresAPIKey: requiresAPIKey
        )
    }

    private func saveProfileAndKey() {
        let profile = currentDraftProfile()
        let trimmedKey = apiKeyDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        session.saveModelConfig(profile: profile, apiKey: trimmedKey.isEmpty ? nil : trimmedKey)
        if !trimmedKey.isEmpty {
            apiKeyDraft = ""
        }
        testStatusText = "Saved endpoint configuration."
        testStatusIsError = false
    }

    private func runConnectionTest() {
        let profile = currentDraftProfile()
        let trimmedKey = apiKeyDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        let keyToUse: String
        if !trimmedKey.isEmpty {
            keyToUse = trimmedKey
        } else if let stored = PhoneSecretStore().get(profile.keychainKey), !stored.isEmpty {
            keyToUse = stored
        } else if !profile.requiresAPIKey {
            keyToUse = ""
        } else {
            testStatusText = "Paste an API key first, or use a local/self-hosted server."
            testStatusIsError = true
            return
        }
        isTestingModel = true
        testStatusText = "Testing endpoint..."
        testStatusIsError = false
        Task {
            let result = await session.testModelKey(profile: profile, apiKey: keyToUse)
            isTestingModel = false
            switch result {
            case .success(let summary):
                testStatusText = "Connected: \(summary)"
                testStatusIsError = false
            case .failure(let error):
                testStatusText = error.localizedDescription
                testStatusIsError = true
            }
        }
    }
}
