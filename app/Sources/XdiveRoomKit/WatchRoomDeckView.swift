import SwiftUI

/// watchOS 11 1-glance room deck (`watch_max_cards: 6`):
/// - Page 0: Room Pulse + Voice Steer Orb (`.handGestureShortcut(.primaryAction)` Double-Tap)
/// - Page 1: Confirm-Pill Card (Double-Tap ONLY when `!action.isDestructive`)
/// - Page 2: Active Peers & Quick Steer (Digital Crown scrollable open-DATA peer cards)
/// - Page 3: Wrist Cursor Gate (`WristCursorSessionGate` default `false` + calibration trigger)
/// - Page 4: Room Pair / Switch (`WatchRoomPairView` — 6-char code redemption decoupled from account OAuth)
public struct WatchRoomDeckView: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.xdiveHostConfig) private var hostConfig

    @ObservedObject public var transport: RoomTransportClient
    public let vault: WatchRoomTokenVault
    public let wristGate = WristCursorSessionGate()

    @ViewState private var selectedPage: Int = 0
    @ViewState private var wristCursorEnabled = false
    @ViewState private var crownPeerIndex: Double = 0.0
    @ViewState private var pairCodeInput = ""
    @ViewState private var pairStatusText: String?

    public init(
        transport: RoomTransportClient,
        vault: WatchRoomTokenVault = WatchRoomTokenVault()
    ) {
        self.transport = transport
        self.vault = vault
    }

    private var look: XdiveLookTokens {
        hostConfig.tokens(for: colorScheme)
    }

    public var body: some View {
        deckBody
            .background(look.backgroundColor.ignoresSafeArea())
            .xdiveLook(look)
            .onAppear {
                if transport.snapshot == nil && transport.phase == .idle {
                    transport.loadInteractivePreview()
                }
            }
    }

    @ViewBuilder
    private var deckBody: some View {
        #if os(watchOS)
        TabView(selection: $selectedPage) {
            roomPulsePage.tag(0)
            confirmPillPage.tag(1)
            activePeersPage.tag(2)
            wristCursorPage.tag(3)
            pairSwitchPage.tag(4)
        }
        .tabViewStyle(.verticalPage)
        #else
        ScrollView {
            VStack(spacing: look.spacingMD) {
                roomPulsePage
                confirmPillPage
                activePeersPage
                wristCursorPage
                pairSwitchPage
            }
            .padding(look.spacingMD)
        }
        #endif
    }

    // MARK: - Page 0: Room Pulse + Voice Steer
    private var roomPulsePage: some View {
        VStack(spacing: look.spacingSM) {
            HStack(spacing: 6) {
                Circle()
                    .fill(statusDotColor)
                    .frame(width: 7, height: 7)
                Text(transport.snapshot?.wakeState.label ?? "Offline")
                    .font(look.font(.caption, weight: .semibold))
                    .foregroundStyle(look.inkSecondaryColor)
                Spacer()
                Text("\(activePeers.count)")
                    .font(look.font(.caption, weight: .bold))
                    .foregroundStyle(look.inkColor)
            }

            Button(action: toggleVoiceSteer) {
                XDiveOrbView(
                    state: transport.isMicLive ? .speaking : .idle,
                    voiceLevel: transport.isMicLive ? 0.6 : 0.0,
                    diameter: 64,
                    showWaveformRing: true
                )
            }
            .buttonStyle(.plain)
            .doubleTapPrimaryAction(isEnabled: true)

            Text(transport.isMicLive ? "Listening..." : (transport.snapshot?.title ?? "Shared room"))
                .font(look.font(.caption, weight: .semibold))
                .foregroundStyle(look.inkColor)
                .lineLimit(1)
        }
        .padding(look.spacingMD)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(look.surfaceColor, in: RoundedRectangle(cornerRadius: look.radiusOuter, style: .continuous))
    }

    // MARK: - Page 1: Confirm-Pill Card (Double-Tap guarded against destructive actions)
    private var confirmPillPage: some View {
        VStack(spacing: look.spacingSM) {
            if let item = transport.snapshot?.pendingConfirm {
                Text(item.actorLabel)
                    .font(look.font(.micro))
                    .foregroundStyle(item.isDestructive ? look.dangerColor : look.warningColor)
                    .lineLimit(1)

                Text(item.summary)
                    .font(look.font(.caption))
                    .foregroundStyle(look.inkColor)
                    .multilineTextAlignment(.center)
                    .lineLimit(4)

                HStack(spacing: 6) {
                    Button {
                        WatchFeelCatalog.shared.trigger(id: "xdive-barge-in-paused")
                        Task { await transport.respondToConfirm(item: item, allow: false) }
                    } label: {
                        Text("Not now")
                            .font(look.font(.caption, weight: .semibold))
                            .foregroundStyle(look.inkColor)
                            .frame(maxWidth: .infinity, minHeight: 38)
                            .background(look.surfaceRaisedColor, in: Capsule())
                    }
                    .buttonStyle(.plain)

                    Button {
                        WatchFeelCatalog.shared.trigger(id: "xdive-confirm-pill-ok")
                        Task { await transport.respondToConfirm(item: item, allow: true) }
                    } label: {
                        Text("Allow")
                            .font(look.font(.caption, weight: .semibold))
                            .foregroundStyle(look.inkOnAccentColor)
                            .frame(maxWidth: .infinity, minHeight: 38)
                            .background(item.isDestructive ? look.dangerColor : look.successColor, in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .doubleTapPrimaryAction(isEnabled: !item.isDestructive)
                }

                if item.isDestructive {
                    Text("Tap explicitly")
                        .font(look.font(.micro))
                        .foregroundStyle(look.dangerColor)
                }
            } else {
                XDiveMarkShape()
                    .fill(look.inkSecondaryColor.opacity(0.4))
                    .frame(width: 28, height: 28)
                Text("No pending approvals")
                    .font(look.font(.caption))
                    .foregroundStyle(look.inkSecondaryColor)
                    .multilineTextAlignment(.center)
            }
        }
        .padding(look.spacingMD)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(look.surfaceColor, in: RoundedRectangle(cornerRadius: look.radiusOuter, style: .continuous))
    }

    // MARK: - Page 2: Active Peers & Quick Steer
    private var activePeersPage: some View {
        let clampedPeers = Array(activePeers.prefix(hostConfig.watchMaxCards))
        return VStack(alignment: .leading, spacing: look.spacingSM) {
            Text("Peers (\(clampedPeers.count))")
                .font(look.font(.caption, weight: .semibold))
                .foregroundStyle(look.inkSecondaryColor)

            ForEach(Array(clampedPeers.enumerated()), id: \.element.id) { index, peer in
                let isSelected = Int(crownPeerIndex.rounded()) == index
                let accent = look.color(fromCSS: peer.accentCSS)
                Button {
                    crownPeerIndex = Double(index)
                    WatchFeelCatalog.shared.trigger(id: "xdive-peer-arrived")
                    Task {
                        await transport.sendActorSteer(targetIDs: [peer.id], text: "Check in", modality: "watch")
                    }
                } label: {
                    HStack(spacing: 8) {
                        Circle()
                            .fill(accent)
                            .frame(width: 8, height: 8)
                        Text(peer.displayName)
                            .font(look.font(.caption, weight: .semibold))
                            .foregroundStyle(look.inkColor)
                            .lineLimit(1)
                        Spacer()
                        Text(peer.harnessLabel ?? peer.kind.rawValue)
                            .font(look.font(.micro))
                            .foregroundStyle(look.inkSecondaryColor)
                    }
                    .padding(.horizontal, 10)
                    .frame(maxWidth: .infinity, minHeight: 34)
                    .background(
                        isSelected ? look.surfaceRaisedColor : look.backgroundColor.opacity(0.4),
                        in: RoundedRectangle(cornerRadius: look.radiusControl, style: .continuous)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: look.radiusControl, style: .continuous)
                            .stroke(isSelected ? accent : look.hairlineColor, lineWidth: isSelected ? 1.5 : 0.8)
                    )
                }
                .buttonStyle(.plain)
            }
        }
        .padding(look.spacingMD)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(look.surfaceColor, in: RoundedRectangle(cornerRadius: look.radiusOuter, style: .continuous))
        .crownPeerScroll(
            value: $crownPeerIndex,
            maxIndex: Double(max(clampedPeers.count - 1, 0))
        )
    }

    // MARK: - Page 3: Wrist Cursor Gate (fail-closed gate)
    private var wristCursorPage: some View {
        VStack(spacing: look.spacingSM) {
            Image(systemName: "cursorarrow.rays")
                .font(look.font(.symbol(22)))
                .foregroundStyle(wristCursorEnabled ? look.brandAccentColor : look.inkSecondaryColor)

            Text("Wrist Cursor")
                .font(look.font(.headline))
                .foregroundStyle(look.inkColor)

            Button {
                wristCursorEnabled.toggle()
                wristGate.setEnabled(wristCursorEnabled)
                WatchFeelCatalog.shared.trigger(id: wristCursorEnabled ? "xdive-peer-arrived" : "xdive-barge-in-paused")
            } label: {
                Text(wristCursorEnabled ? "Pause Cursor" : "Arm Cursor")
                    .font(look.font(.caption, weight: .semibold))
                    .foregroundStyle(wristCursorEnabled ? look.inkOnAccentColor : look.inkColor)
                    .frame(maxWidth: .infinity, minHeight: 40)
                    .background(
                        wristCursorEnabled ? look.brandAccentColor : look.surfaceRaisedColor,
                        in: Capsule()
                    )
            }
            .buttonStyle(.plain)

            Button {
                wristGate.handleReconnect()
                wristCursorEnabled = false
                WatchFeelCatalog.shared.trigger(id: "xdive-silent-cue-ack")
            } label: {
                Text("Recalibrate")
                    .font(look.font(.micro))
                    .foregroundStyle(look.inkSecondaryColor)
                    .frame(maxWidth: .infinity, minHeight: 30)
            }
            .buttonStyle(.plain)
        }
        .padding(look.spacingMD)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(look.surfaceColor, in: RoundedRectangle(cornerRadius: look.radiusOuter, style: .continuous))
    }

    // MARK: - Page 4: Room Pair / Switch
    private var pairSwitchPage: some View {
        WatchRoomPairView(
            vault: vault,
            origin: hostConfig.defaultJoinOrigin,
            pairCodeInput: $pairCodeInput,
            statusText: $pairStatusText
        ) { record in
            if let url = URL(string: record.originURL) {
                Task {
                    await transport.connect(roomID: record.roomID, origin: url, bearerToken: record.watchRoomToken)
                    selectedPage = 0
                }
            }
        }
    }

    private func toggleVoiceSteer() {
        let nextLive = !transport.isMicLive
        transport.setMicLive(nextLive)
        WatchFeelCatalog.shared.trigger(id: nextLive ? "xdive-peer-arrived" : "xdive-barge-in-paused")
        if nextLive {
            Task { await transport.claimAttentionHere() }
        }
    }

    private var activePeers: [RoomPeer] {
        let roomPeers = transport.snapshot?.peers ?? []
        return roomPeers.isEmpty ? transport.catalogPeers : roomPeers
    }

    private var statusDotColor: Color {
        if transport.phase == .revoked || transport.phase == .offline { return look.dangerColor }
        switch transport.snapshot?.wakeState {
        case .awakeUnlocked: return look.successColor
        case .awakeLocked, .waking: return look.warningColor
        default: return look.dangerColor
        }
    }
}

/// Decoupled 6-char pairing & room switcher view (works with zero external account login).
public struct WatchRoomPairView: View {
    @Environment(\.xdiveLook) private var look

    public let vault: WatchRoomTokenVault
    public let origin: URL
    @Binding public var pairCodeInput: String
    @Binding public var statusText: String?
    public var onPaired: (WatchRoomTokenRecord) -> Void

    public init(
        vault: WatchRoomTokenVault,
        origin: URL,
        pairCodeInput: Binding<String>,
        statusText: Binding<String?>,
        onPaired: @escaping (WatchRoomTokenRecord) -> Void
    ) {
        self.vault = vault
        self.origin = origin
        self._pairCodeInput = pairCodeInput
        self._statusText = statusText
        self.onPaired = onPaired
    }

    public var body: some View {
        VStack(spacing: look.spacingSM) {
            Text("Pair Room")
                .font(look.font(.headline))
                .foregroundStyle(look.inkColor)

            TextField("6-char code", text: $pairCodeInput)
                .font(look.font(.mono))
                .foregroundStyle(look.inkColor)
                .padding(.horizontal, 8)
                .frame(minHeight: 36)
                .background(look.surfaceRaisedColor, in: RoundedRectangle(cornerRadius: look.radiusControl, style: .continuous))

            Button {
                let code = pairCodeInput
                Task {
                    do {
                        let record = try await vault.redeemPairCode(code, origin: origin)
                        statusText = "Paired"
                        pairCodeInput = ""
                        onPaired(record)
                    } catch {
                        statusText = "Check code"
                    }
                }
            } label: {
                Text("Connect")
                    .font(look.font(.caption, weight: .semibold))
                    .foregroundStyle(look.inkOnAccentColor)
                    .frame(maxWidth: .infinity, minHeight: 38)
                    .background(look.brandAccentColor, in: Capsule())
            }
            .buttonStyle(.plain)

            if let statusText {
                Text(statusText)
                    .font(look.font(.micro))
                    .foregroundStyle(look.inkSecondaryColor)
            }
        }
        .padding(look.spacingMD)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(look.surfaceColor, in: RoundedRectangle(cornerRadius: look.radiusOuter, style: .continuous))
    }
}

private extension View {
    @ViewBuilder
    func doubleTapPrimaryAction(isEnabled: Bool) -> some View {
        #if os(watchOS)
        self.handGestureShortcut(.primaryAction, isEnabled: isEnabled)
        #else
        self
        #endif
    }

    @ViewBuilder
    func crownPeerScroll(value: Binding<Double>, maxIndex: Double) -> some View {
        #if os(watchOS)
        self
            .focusable(true)
            .digitalCrownRotation(
                value,
                from: 0.0,
                through: max(maxIndex, 0.0),
                by: 1.0,
                sensitivity: .low,
                isContinuous: false,
                isHapticFeedbackEnabled: true
            )
        #else
        self
        #endif
    }
}
