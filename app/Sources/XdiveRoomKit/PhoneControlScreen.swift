#if os(iOS)
import SwiftUI
import UIKit

/// xDive uses this phone: opens apps, taps and scrolls, by the person's voice. One thing to press at the top, and what it needs
/// to work folded away underneath.
public struct PhoneControlScreen: View {
    @ObservedObject var session: PhoneControlSession
    let leave: (() -> Void)?
    @StateObject private var voice = VoiceCaptureEngine()
    @ViewState private var opened: String?
    @ViewState private var hasCopied = false
    @Environment(\.xdiveLook) private var look
    @Environment(\.accessibilityReduceMotion) private var isStill
    @Environment(\.openURL) private var openURL

    public init(session: PhoneControlSession, leave: (() -> Void)? = nil) {
        self.session = session
        self.leave = leave
    }

    public var body: some View {
        ScrollView {
            VStack(spacing: 24) {
                orb
                VStack(spacing: 8) {
                    Text(title).font(look.font(.display)).foregroundStyle(look.inkColor).multilineTextAlignment(.center).contentTransition(.opacity)
                    if let words { Text(words.text).font(look.font(.body)).foregroundStyle(words.isWrong ? look.dangerColor : look.inkSecondaryColor).multilineTextAlignment(.center) }
                }
                .padding(.horizontal, 16)
                if session.isPairingDeviceHub { pairing.transition(.scale(scale: 0.9).combined(with: .opacity)) } else { main }
                VStack(spacing: 0) {
                    part("Permission", session.isDeviceHubPaired ? "On" : "Off") { permission }
                    part("Tunnel", session.isTunnelConnected ? "On" : "Off") { tunnel }
                    part("Model", session.isModelReady ? session.activeModelSummary : "None") { PhoneModels(session: session, store: session.localModelStore) }
                    part("Older helper", session.isRunnerPaired ? "On" : "Off") { runner }
                    if !session.recentLog.isEmpty { part("What happened", "") { log } }
                }
                .padding(.top, 8)
            }
            .padding(.horizontal, 24)
            .padding(.vertical, 24)
            .frame(maxWidth: 520)
            .frame(maxWidth: .infinity)
        }
        .overlay(alignment: .topTrailing) {
            if let leave {
                Button(action: leave) { Image(systemName: "xmark").font(look.font(.symbol(17))).foregroundStyle(look.inkColor).frame(width: 48, height: 48).modifier(RoomGlass(isPressable: true)) }
                    .buttonStyle(RoomPress()).accessibilityLabel("Close").padding(16)
            }
        }
        .animation(.room(isStill), value: opened)
        .animation(.room(isStill), value: session.isPairingDeviceHub)
        .animation(.room(isStill), value: session.isSessionActive)
        .task { await session.refreshStatus() }
        .onDisappear { if voice.isListening, !session.isSessionActive { voice.cancelListening() } }
    }

    // MARK: What it does now

    private var isOn: Bool { session.isSessionActive || voice.isListening }

    private var orb: some View {
        XDiveOrbView(state: session.phase == .confirming ? .confirming : isOn ? .speaking : .idle, voiceLevel: voice.isListening ? voice.voiceLevel : 0, diameter: 132, showWaveformRing: true)
            .padding(.top, 24)
            .accessibilityHidden(true)
    }

    private var title: String {
        if session.isSessionActive { return session.statusLabel.isEmpty ? "Listening" : session.statusLabel }
        if session.isPairingDeviceHub { return "Allow it once" }
        return session.isDeviceHubPaired ? "Ready" : "Use this phone by voice"
    }

    private var words: (text: String, isWrong: Bool)? {
        func some(_ text: String?) -> String? { text.flatMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0 } }
        if let wrong = some(voice.permissionError) ?? some(session.problemText) { return (wrong, true) }
        if voice.isListening, let heard = some(voice.liveTranscript) { return (heard, false) }
        return (some(session.lastActionText) ?? some(session.heardText).map { "“\($0)”" }).map { ($0, false) }
    }

    @ViewBuilder
    private var main: some View {
        VStack(spacing: 8) {
            if session.phase == .confirming, let seconds = session.countdownSeconds {
                RoomButton("Stop (\(seconds))") { Task { await session.cancelPendingConfirmation() } }
            } else if !session.isDeviceHubPaired, session.isDeviceHubAvailable {
                RoomButton("Turn on") { Task { await session.startZeroOverlayPairing() } }
            } else {
                RoomButton(isOn ? "Stop listening" : "Start listening", act: toggle)
            }
            if session.isDeviceHubPaired || session.isRunnerPaired { RoomButton("Go to the Home Screen", isFirst: false) { Task { await session.handleUtterance("Go Home") } } }
        }
    }

    private func toggle() {
        voice.clearError()
        guard !isOn else {
            voice.cancelListening()
            RoomMoment.plain(.voiceOff)
            Task { await session.stopSession() }
            return
        }
        RoomMoment.plain(.voiceOn)
        Task {
            await session.startSession()
            guard session.isSessionActive else { return }
            voice.startContinuousListening(onPartial: { words in Task { await session.handlePartial(words) } }, onUtterance: { words in Task { await session.handleUtterance(words) } })
        }
    }

    // MARK: Letting it

    private var pairing: some View {
        let code = session.activePairingCode ?? ""
        return VStack(spacing: 16) {
            if code.isEmpty { RoomWaiting().frame(width: 96, height: 96) } else {
                Text(code).font(look.font(.display)).monospacedDigit().tracking(4).foregroundStyle(look.inkColor).textSelection(.enabled)
            }
            VStack(alignment: .leading, spacing: 8) {
                ForEach(Array(["Settings, Privacy & Security, Developer Mode", "This app, under Other Devices", "Your passcode, then this code"].enumerated()), id: \.offset) { index, step in
                    HStack(alignment: .firstTextBaseline, spacing: 12) {
                        Text("\(index + 1)").font(look.font(.headline)).foregroundStyle(look.inkSecondaryColor)
                        Text(step).font(look.font(.body)).foregroundStyle(look.inkColor)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if let status = session.pairingStatusText, !status.isEmpty { Text(status).font(look.font(.callout)).foregroundStyle(look.inkSecondaryColor).multilineTextAlignment(.center) }
            RoomButton(hasCopied ? "Copied. Open Settings" : "Copy it and open Settings") {
                UIPasteboard.general.string = code.replacingOccurrences(of: " ", with: "")
                hasCopied = true
                if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
            }
            .disabled(code.isEmpty)
            RoomButton("Cancel", isFirst: false) { hasCopied = false; session.cancelZeroOverlayPairing() }
        }
    }

    private var permission: some View {
        VStack(spacing: 8) {
            small(session.isPairingDeviceHub ? "Cancel" : session.isDeviceHubPaired ? "Allow it again" : "Turn on") {
                if session.isPairingDeviceHub { session.cancelZeroOverlayPairing() } else { Task { await session.startZeroOverlayPairing() } }
            }
            if session.isDeviceHubPaired { small("Take it back", isLast: true) { session.unpairZeroOverlay() } }
        }
    }

    private var tunnel: some View {
        small(session.isTunnelConnected ? "Turn off" : "Turn on") { if session.isTunnelConnected { session.disconnectTunnel() } else { Task { await session.connectTunnel() } } }
    }

    private var runner: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let id = session.runnerDeviceID, !id.isEmpty { Text(id).font(look.font(.mono)).foregroundStyle(look.inkSecondaryColor).textSelection(.enabled) }
            small(session.isRunnerPaired ? "Pair again" : "Pair this iPhone") { Task { await session.pairRunner() } }
            small("Look again") { Task { await session.refreshStatus() } }
            if session.isRunnerPaired { small("Unpair", isLast: true) { session.unpairRunner() } }
        }
    }

    private var log: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(Array(session.recentLog.suffix(12).enumerated()), id: \.offset) { _, line in Text(line).font(look.font(.caption)).foregroundStyle(look.inkSecondaryColor).fixedSize(horizontal: false, vertical: true) }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    // MARK: Its parts

    private func small(_ title: String, isLast: Bool = false, _ act: @escaping () -> Void) -> some View { SmallButton(title: title, isLast: isLast, act: act) }

    private func part<Inside: View>(_ name: String, _ now: String, @ViewBuilder _ inside: () -> Inside) -> some View {
        let isOpen = opened == name
        return VStack(alignment: .leading, spacing: 0) {
            Button { opened = isOpen ? nil : name } label: {
                HStack(spacing: 12) {
                    Text(name).font(look.font(.headline)).foregroundStyle(look.inkColor)
                    Spacer(minLength: 8)
                    Text(now).font(look.font(.callout)).foregroundStyle(look.inkSecondaryColor).lineLimit(1)
                    Image(systemName: "chevron.down").font(look.font(.symbol(13))).foregroundStyle(look.inkSecondaryColor).rotationEffect(.degrees(isOpen ? 180 : 0))
                }
                .frame(minHeight: 52)
            }
            .buttonStyle(RoomPress())
            .accessibilityElement(children: .combine)
            .accessibilityValue(isOpen ? "Open" : "Closed")
            if isOpen { inside().padding(.bottom, 16).transition(.opacity.combined(with: .offset(y: -8))) }
        }
    }
}

private struct SmallButton: View {
    let title: String
    var isLast = false
    let act: () -> Void
    @Environment(\.xdiveLook) private var look
    var body: some View {
        Button(action: act) {
            Text(title).font(look.font(.headline)).foregroundStyle(isLast ? look.dangerColor : look.inkColor).frame(maxWidth: .infinity, minHeight: 48).modifier(RoomGlass(isPressable: true))
        }
        .buttonStyle(RoomPress())
    }
}

/// The model that looks at the screen: one on this phone, or one on a server of the person's own.
private struct PhoneModels: View {
    @ObservedObject var session: PhoneControlSession
    @ObservedObject var store: OnDeviceModelStore
    @ViewState private var address = ""
    @ViewState private var model = ""
    @ViewState private var places = "normalized1000"
    @ViewState private var needsKey = false
    @ViewState private var key = ""
    @ViewState private var said: (words: String, isWrong: Bool)?
    @ViewState private var isTrying = false
    @Environment(\.xdiveLook) private var look

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            choice([("On this phone", session.brainMode == .onDeviceLocal), ("My own server", session.brainMode == .remoteEndpoint)]) { session.setBrainMode($0 == 0 ? .onDeviceLocal : .remoteEndpoint) }
            if session.brainMode == .onDeviceLocal { onPhone } else { onServer }
        }
        .onAppear {
            let now = session.modelProfile
            (address, model, places, needsKey) = (now.endpointURL, now.modelID, now.coordinateMode, now.requiresAPIKey)
        }
    }

    @ViewBuilder
    private var onPhone: some View {
        ForEach(store.catalog) { item in
            let isHere = store.isDownloaded(item.id), isComing = store.downloadingModelID == item.id, isUsed = isHere && store.selectedModelID == item.id
            VStack(alignment: .leading, spacing: 8) {
                HStack(alignment: .firstTextBaseline) {
                    Text(item.displayName).font(look.font(.headline)).foregroundStyle(look.inkColor)
                    Spacer()
                    Text(isUsed ? "In use" : item.approxSizeLabel).font(look.font(.callout)).foregroundStyle(isUsed ? look.successColor : look.inkSecondaryColor)
                }
                Text(item.subtitle).font(look.font(.callout)).foregroundStyle(look.inkSecondaryColor)
                if isComing {
                    ProgressView(value: store.downloadProgress).tint(look.brandAccentColor)
                    SmallButton(title: "Stop at \(Int((store.downloadProgress * 100).rounded()))%") { store.cancelDownload() }
                } else if isHere {
                    HStack(spacing: 8) {
                        if !isUsed { SmallButton(title: "Use") { store.selectModel(item.id); session.setBrainMode(.onDeviceLocal) } }
                        SmallButton(title: "Delete", isLast: true) { store.deleteModel(item) }
                    }
                } else {
                    SmallButton(title: "Download") { store.download(item) }
                }
            }
        }
        if let wrong = store.downloadErrorText, !wrong.isEmpty { Text(wrong).font(look.font(.callout)).foregroundStyle(look.dangerColor) }
        else if store.downloadingModelID == nil, let status = store.downloadStatusText, !status.isEmpty { Text(status).font(look.font(.callout)).foregroundStyle(look.inkSecondaryColor) }
    }

    @ViewBuilder
    private var onServer: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(PhoneModelProfile.starterProfiles) { start in
                    let isChosen = address == start.endpointURL && model == start.modelID
                    Button { (address, model, places, needsKey) = (start.endpointURL, start.modelID, start.coordinateMode, start.requiresAPIKey); said = nil } label: {
                        Text(start.displayName).font(look.font(.callout)).foregroundStyle(look.inkColor).padding(.horizontal, 12).frame(minHeight: 44).modifier(RoomGlass(isLit: isChosen, isPressable: true))
                    }
                    .buttonStyle(RoomPress()).accessibilityAddTraits(isChosen ? .isSelected : [])
                }
            }
        }
        .scrollClipDisabled()
        field("Address") { TextField("http://", text: $address).keyboardType(.URL) }
        field("Model") { TextField("Name", text: $model) }
        field("Where it taps") { choice([("0 to 1000", places == "normalized1000"), ("Points", places == "points")]) { places = $0 == 0 ? "normalized1000" : "points" } }
        field(session.hasAPIKey ? "Key, saved" : needsKey ? "Key" : "Key, if it needs one") {
            HStack(spacing: 8) {
                SecureField(session.hasAPIKey ? "A new one" : "", text: $key)
                PasteButton(payloadType: String.self) { if let pasted = $0.first { key = pasted.trimmingCharacters(in: .whitespacesAndNewlines) } }
                    .labelStyle(.titleOnly).buttonBorderShape(.roundedRectangle(radius: look.radiusControl)).tint(look.inkSecondaryColor)
            }
        }
        HStack(spacing: 8) {
            SmallButton(title: isTrying ? "Trying" : "Try it", act: tryIt).disabled(isTrying)
            SmallButton(title: "Save", act: save)
        }
        if session.hasAPIKey { SmallButton(title: "Delete the key", isLast: true) { session.clearAPIKey(); key = ""; said = ("The key is gone from this phone.", false) } }
        if let said { Text(said.words).font(look.font(.callout)).foregroundStyle(said.isWrong ? look.dangerColor : look.successColor) }
    }

    private func field<Inside: View>(_ name: String, @ViewBuilder _ inside: () -> Inside) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(name).font(look.font(.callout)).foregroundStyle(look.inkSecondaryColor)
            inside().font(look.font(.body)).foregroundStyle(look.inkColor).textInputAutocapitalization(.never).autocorrectionDisabled()
                .padding(.horizontal, 12).frame(minHeight: 48)
                .background(look.inkColor.opacity(0.07), in: RoundedRectangle(cornerRadius: look.radiusControl, style: .continuous))
        }
    }

    private func choice(_ ways: [(name: String, isOn: Bool)], _ pick: @escaping (Int) -> Void) -> some View {
        HStack(spacing: 4) {
            ForEach(Array(ways.enumerated()), id: \.offset) { index, way in
                Button { pick(index) } label: {
                    Text(way.name).font(look.font(.callout, weight: way.isOn ? .semibold : .medium)).foregroundStyle(way.isOn ? look.inkColor : look.inkSecondaryColor).frame(maxWidth: .infinity, minHeight: 44)
                        .background { if way.isOn { RoundedRectangle(cornerRadius: look.radiusControl, style: .continuous).fill(look.inkColor.opacity(0.12)) } }
                }
                .buttonStyle(RoomPress()).accessibilityAddTraits(way.isOn ? .isSelected : [])
            }
        }
    }

    // MARK: Saving and trying

    private var draft: PhoneModelProfile {
        let name = model.trimmingCharacters(in: .whitespacesAndNewlines)
        return PhoneModelProfile(id: "custom-active", displayName: name.isEmpty ? "My model" : name, endpointURL: address.trimmingCharacters(in: .whitespacesAndNewlines), modelID: name,
                                 coordinateMode: places, sendsScreenshot: true, timeoutSeconds: 30, keychainKey: session.modelProfile.keychainKey, requiresAPIKey: needsKey)
    }

    private func save() {
        let new = key.trimmingCharacters(in: .whitespacesAndNewlines)
        session.saveModelConfig(profile: draft, apiKey: new.isEmpty ? nil : new)
        key = ""
        said = ("Saved", false)
    }

    private func tryIt() {
        let profile = draft, new = key.trimmingCharacters(in: .whitespacesAndNewlines)
        let used = new.isEmpty ? PhoneSecretStore().get(profile.keychainKey) ?? "" : new
        guard !used.isEmpty || !profile.requiresAPIKey else { said = ("It needs its key first.", true); return }
        isTrying = true
        said = nil
        Task {
            defer { isTrying = false }
            switch await session.testModelKey(profile: profile, apiKey: used) {
            case let .success(summary): said = ("It answered: \(summary)", false)
            case let .failure(wrong): said = (wrong.localizedDescription, true)
            }
        }
    }
}
#endif
