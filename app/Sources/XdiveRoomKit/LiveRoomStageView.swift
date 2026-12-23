import SwiftUI
#if os(iOS)
import UIKit
#endif

/// Open-DATA avatar strip capped at `maxVisible` circles plus `+N` overflow badge.
public struct PeerPresenceStrip: View {
    @Environment(\.xdiveLook) private var look

    public var peers: [RoomPeer]
    public var maxVisible: Int
    public var onTap: () -> Void

    public init(peers: [RoomPeer], maxVisible: Int = 3, onTap: @escaping () -> Void) {
        self.peers = peers
        self.maxVisible = max(1, maxVisible)
        self.onTap = onTap
    }

    public var body: some View {
        Button(action: onTap) {
            HStack(spacing: -6) {
                ForEach(Array(peers.prefix(maxVisible))) { peer in
                    let peerColor = look.color(fromCSS: peer.accentCSS)
                    ZStack {
                        Circle()
                            .fill(peerColor.opacity(0.22))
                            .frame(width: 24, height: 24)
                        Circle()
                            .stroke(
                                peer.presence == .speaking ? peerColor : look.hairlineColor,
                                lineWidth: peer.presence == .speaking ? 1.8 : 1.0
                            )
                            .frame(width: 24, height: 24)
                        Text(peer.monogram)
                            .font(look.font(.micro))
                            .foregroundStyle(look.inkColor)
                    }
                }
                if peers.count > maxVisible {
                    Text("+\(peers.count - maxVisible)")
                        .font(look.font(.micro))
                        .foregroundStyle(look.inkColor)
                        .padding(.horizontal, 6)
                        .frame(height: 24)
                        .background(look.surfaceRaisedColor, in: Capsule())
                        .overlay(Capsule().stroke(look.hairlineColor, lineWidth: 1))
                }
            }
            .padding(.horizontal, 2)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(peers.count) participants in room")
    }
}

/// Full-text 4-line approval card with 48 pt `Pause` and `Allow` buttons.
public struct RoomConfirmCard: View {
    @Environment(\.xdiveLook) private var look

    public var item: ConfirmActionItem
    public var onPause: () -> Void
    public var onAllow: () -> Void

    public init(item: ConfirmActionItem, onPause: @escaping () -> Void, onAllow: @escaping () -> Void) {
        self.item = item
        self.onPause = onPause
        self.onAllow = onAllow
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: look.spacingMD) {
            HStack(spacing: look.spacingSM) {
                Circle()
                    .fill(item.isDestructive ? look.dangerColor : look.warningColor)
                    .frame(width: 8, height: 8)
                Text(item.actorLabel)
                    .font(look.font(.caption, weight: .semibold))
                    .foregroundStyle(look.inkSecondaryColor)
                Spacer()
                if item.isDestructive {
                    Text("Explicit tap")
                        .font(look.font(.micro))
                        .foregroundStyle(look.dangerColor)
                }
            }

            Text(item.summary)
                .font(look.font(.body, weight: .medium))
                .foregroundStyle(look.inkColor)
                .lineLimit(4)
                .fixedSize(horizontal: false, vertical: true)

            HStack(spacing: look.spacingSM) {
                Button(action: onPause) {
                    Text("Pause")
                        .font(look.font(.headline))
                        .foregroundStyle(look.inkColor)
                        .frame(maxWidth: .infinity, minHeight: 48)
                        .background(look.surfaceRaisedColor, in: RoundedRectangle(cornerRadius: look.radiusControl, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: look.radiusControl, style: .continuous)
                                .stroke(look.hairlineColor, lineWidth: 1)
                        )
                }
                .buttonStyle(.plain)

                Button(action: onAllow) {
                    Text("Allow")
                        .font(look.font(.headline))
                        .foregroundStyle(look.inkOnAccentColor)
                        .frame(maxWidth: .infinity, minHeight: 48)
                        .background(
                            item.isDestructive ? look.dangerColor : look.successColor,
                            in: RoundedRectangle(cornerRadius: look.radiusControl, style: .continuous)
                        )
                }
                .buttonStyle(.plain)
            }
        }
        .padding(look.spacingLG)
        .background(look.surfaceColor, in: RoundedRectangle(cornerRadius: look.radiusOuter, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: look.radiusOuter, style: .continuous)
                .stroke(look.hairlineColor, lineWidth: 1)
        )
    }
}

/// L083 1-screen full-bleed mobile room & standalone phone control stage.
/// Built strictly with custom `Button` + `ScrollView` + `VStack`/`HStack` sheets and `XdiveLookTokens`.
public struct LiveRoomStageView: View {
    public enum StageMode: String, Sendable {
        case thisPhone
        case macRoom
    }

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.xdiveHostConfig) private var hostConfig

    @ObservedObject public var transport: RoomTransportClient
    @ObservedObject public var phoneControl: PhoneControlSession
    public var customRemoteSurface: AnyView?

    @StateObject private var voiceCapture = VoiceCaptureEngine()
    @ViewState private var stageMode: StageMode = .thisPhone
    @ViewState private var isDrawingEnabled = false
    @ViewState private var isInkPinned = false
    @ViewState private var showMoreSheet = false
    @ViewState private var showJoinSheet = false
    @ViewState private var showPeersSheet = false
    @ViewState private var showQRScanner = false
    @ViewState private var showPhoneSetupSheet = false
    @ViewState private var activeHandoff: CursorHandoffEvent?
    @ViewState private var activeHandoffStart: Date?
    @ViewState private var joinLinkInput = ""
    @ViewState private var pairCodeInput = ""
    @ViewState private var joinErrorText: String?
    @ViewState private var localNotice: String?
    @ViewState private var voiceSteerDraft = ""
    @ViewState private var mintedPairCode: String?

    public init(
        transport: RoomTransportClient,
        phoneControl: PhoneControlSession? = nil,
        customRemoteSurface: AnyView? = nil
    ) {
        self.transport = transport
        self.phoneControl = phoneControl ?? PhoneControlSession()
        self.customRemoteSurface = customRemoteSurface
    }

    private var look: XdiveLookTokens {
        hostConfig.tokens(for: colorScheme)
    }

    public var body: some View {
        ZStack {
            look.backgroundColor.ignoresSafeArea()

            // Full-bleed stage surface
            stageViewport
                .ignoresSafeArea()

            // Normalized spatial ink & laser ping layer ONLY over a live connected Mac room
            // (never intercepting taps on This iPhone controls or Mac onboarding buttons!)
            if stageMode == .macRoom && transport.phase == .connected {
                SpatialInkOverlay(
                    strokes: transport.strokes,
                    pings: transport.pings,
                    isDrawingEnabled: isDrawingEnabled,
                    isPinned: isInkPinned,
                    localActorID: transport.deviceID,
                    activeSurfaceID: transport.snapshot?.activeSurfaceID,
                    onCommitStroke: { stroke in
                        WatchFeelCatalog.shared.trigger(id: "xdive-peer-arrived")
                        Task { await transport.sendStroke(stroke) }
                    },
                    onPing: { ping in
                        WatchFeelCatalog.shared.trigger(id: "xdive-peer-arrived")
                        Task { await transport.sendPing(ping) }
                    }
                )
                .ignoresSafeArea()
            }

            // Signature Mac <-> phone cursor handoff choreography overlay
            CursorHandoffOverlay(
                event: activeHandoff,
                startedAt: activeHandoffStart,
                onComplete: {
                    activeHandoff = nil
                    activeHandoffStart = nil
                }
            )
            .ignoresSafeArea()

            // Floating HUD chrome (36 pt top bar + optional confirm card + live caption pill + thumb-zone bottom dock)
            VStack(spacing: look.spacingSM) {
                topBar
                Spacer()
                if let confirm = transport.snapshot?.pendingConfirm {
                    RoomConfirmCard(
                        item: confirm,
                        onPause: {
                            WatchFeelCatalog.shared.trigger(id: "xdive-barge-in-paused")
                            Task { await transport.respondToConfirm(item: confirm, allow: false) }
                        },
                        onAllow: {
                            WatchFeelCatalog.shared.trigger(id: "xdive-confirm-pill-ok")
                            Task { await transport.respondToConfirm(item: confirm, allow: true) }
                        }
                    )
                    .padding(.horizontal, look.spacingMD)
                }
                if let caption = activeCaptionBanner {
                    captionPill(text: caption.text, isError: caption.isError)
                        .padding(.horizontal, look.spacingSM)
                }
                bottomDock
            }
            .padding(.horizontal, look.spacingMD)
            .padding(.top, look.spacingSM)
            .padding(.bottom, look.spacingSM)
        }
        .xdiveLook(look)
        .onAppear {
            if transport.phase != .idle || transport.activeRoomURL != nil {
                stageMode = .macRoom
            }
            transport.onHandoffReceived = { event in
                triggerHandoffVisual(event)
            }
            Task { await phoneControl.refreshStatus() }
        }
        .onChange(of: transport.phase) { _, newPhase in
            if newPhase == .connected || newPhase == .connecting {
                stageMode = .macRoom
            }
        }
        .onChange(of: voiceCapture.isListening) { _, listening in
            transport.setMicLive(listening)
        }
        .onDisappear {
            if voiceCapture.isListening && !phoneControl.isSessionActive {
                voiceCapture.cancelListening()
                transport.setMicLive(false)
            }
        }
        .sheet(isPresented: $showMoreSheet) {
            moreSheet
                .xdiveLook(look)
        }
        .sheet(isPresented: $showJoinSheet) {
            joinSheet
                .xdiveLook(look)
        }
        .sheet(isPresented: $showPeersSheet) {
            peersSheet
                .xdiveLook(look)
        }
        .sheet(isPresented: $showQRScanner) {
            QRScannerView(
                onScanned: { scanned in
                    handleScannedRoomLink(scanned)
                }
            )
            .xdiveLook(look)
        }
        .sheet(isPresented: $showPhoneSetupSheet) {
            PhoneControlSetupSheet(session: phoneControl) {
                showPhoneSetupSheet = false
            }
            .xdiveLook(look)
        }
    }

    private var stageViewport: some View {
        Group {
            if stageMode == .thisPhone && customRemoteSurface == nil {
                thisPhoneControlStage
            } else if transport.phase == .revoked {
                VStack(spacing: look.spacingMD) {
                    XDiveMarkShape()
                        .fill(look.inkSecondaryColor)
                        .frame(width: 48, height: 48)
                    Text("This share has ended")
                        .font(look.font(.title))
                        .foregroundStyle(look.inkColor)
                    Button {
                        transport.disconnect()
                    } label: {
                        Text("Connect again")
                            .font(look.font(.headline))
                            .foregroundStyle(look.inkOnAccentColor)
                            .padding(.horizontal, 20)
                            .frame(minHeight: look.minTapTarget)
                            .background(look.brandAccentColor, in: Capsule())
                    }
                    .buttonStyle(.plain)
                }
            } else if let customRemoteSurface {
                customRemoteSurface
            } else if let roomURL = transport.activeRoomURL {
                RoomWebStageView(url: roomURL)
            } else if transport.phase == .idle {
                connectOnboardingCard
            } else {
                interactiveRoomBackdrop
            }
        }
    }

    private var thisPhoneControlStage: some View {
        ZStack {
            LinearGradient(
                colors: [look.backgroundColor, look.surfaceColor, look.backgroundColor],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
            VStack(spacing: look.spacingLG) {
                XDiveMarkShape()
                    .fill(phoneControl.isSessionActive ? look.brandAccentColor : look.inkColor.opacity(0.22))
                    .frame(width: 52, height: 52)

                VStack(spacing: 6) {
                    Text(thisPhoneHeadline)
                        .font(look.font(.display))
                        .foregroundStyle(look.inkColor)
                        .multilineTextAlignment(.center)

                    Text(thisPhoneSubtitle)
                        .font(look.font(.callout))
                        .foregroundStyle(look.inkSecondaryColor)
                        .multilineTextAlignment(.center)
                }

                // Live 6-digit one-time permission code card
                if phoneControl.isPairingDeviceHub {
                    VStack(spacing: look.spacingMD) {
                        if let code = phoneControl.activePairingCode, !code.isEmpty {
                            Text(code)
                                .font(look.font(.display))
                                .foregroundStyle(look.inkColor)
                                .padding(.vertical, 4)
                        } else {
                            Text("Preparing code...")
                                .font(look.font(.headline))
                                .foregroundStyle(look.inkColor)
                        }

                        Text("Open Settings > Privacy & Security > Developer Mode, tap Trillion under Other Devices, enter your iPhone passcode first, then enter this 6-digit code.")
                            .font(look.font(.caption))
                            .foregroundStyle(look.inkSecondaryColor)
                            .multilineTextAlignment(.center)

                        if let status = phoneControl.pairingStatusText, !status.isEmpty {
                            Text(status)
                                .font(look.font(.micro))
                                .foregroundStyle(look.successColor)
                                .multilineTextAlignment(.center)
                        }

                        HStack(spacing: look.spacingSM) {
                            #if os(iOS)
                            if let code = phoneControl.activePairingCode, !code.isEmpty {
                                Button {
                                    UIPasteboard.general.string = code.replacingOccurrences(of: " ", with: "")
                                    localNotice = "Copied \(code). Enter your iPhone passcode first, then this code."
                                } label: {
                                    Text("Copy Code")
                                        .font(look.font(.headline))
                                        .foregroundStyle(look.inkOnAccentColor)
                                        .frame(maxWidth: .infinity, minHeight: 46)
                                        .background(look.brandAccentColor, in: RoundedRectangle(cornerRadius: look.radiusControl, style: .continuous))
                                }
                                .buttonStyle(.plain)
                            }

                            Button {
                                if let settingsURL = URL(string: UIApplication.openSettingsURLString) {
                                    UIApplication.shared.open(settingsURL)
                                }
                            } label: {
                                Text("Settings")
                                    .font(look.font(.callout, weight: .semibold))
                                    .foregroundStyle(look.inkColor)
                                    .frame(maxWidth: .infinity, minHeight: 46)
                                    .background(look.surfaceRaisedColor, in: RoundedRectangle(cornerRadius: look.radiusControl, style: .continuous))
                                    .overlay(
                                        RoundedRectangle(cornerRadius: look.radiusControl, style: .continuous)
                                            .stroke(look.hairlineColor, lineWidth: 1)
                                    )
                            }
                            .buttonStyle(.plain)
                            #endif

                            Button {
                                phoneControl.cancelZeroOverlayPairing()
                            } label: {
                                Text("Cancel")
                                    .font(look.font(.callout, weight: .semibold))
                                    .foregroundStyle(look.inkColor)
                                    .padding(.horizontal, 14)
                                    .frame(minHeight: 46)
                                    .background(look.surfaceRaisedColor, in: RoundedRectangle(cornerRadius: look.radiusControl, style: .continuous))
                                    .overlay(
                                        RoundedRectangle(cornerRadius: look.radiusControl, style: .continuous)
                                            .stroke(look.hairlineColor, lineWidth: 1)
                                    )
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(look.spacingMD)
                    .frame(maxWidth: .infinity)
                    .background(look.surfaceColor, in: RoundedRectangle(cornerRadius: look.radiusInner, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: look.radiusInner, style: .continuous)
                            .stroke(look.brandAccentColor.opacity(0.65), lineWidth: 1)
                    )
                }

                // Risky-action countdown cancel card
                if phoneControl.phase == .confirming, let seconds = phoneControl.countdownSeconds {
                    Button {
                        Task { await phoneControl.cancelPendingConfirmation() }
                    } label: {
                        Text("Cancel (\(seconds)s)")
                            .font(look.font(.headline))
                            .foregroundStyle(look.inkOnAccentColor)
                            .frame(maxWidth: .infinity, minHeight: 48)
                            .background(look.dangerColor, in: RoundedRectangle(cornerRadius: look.radiusControl, style: .continuous))
                    }
                    .buttonStyle(.plain)
                }

                // Primary human CTA
                if !phoneControl.isPairingDeviceHub {
                    if !phoneControl.isDeviceHubPaired && phoneControl.isDeviceHubAvailable {
                        Button {
                            localNotice = nil
                            Task { await phoneControl.startZeroOverlayPairing() }
                        } label: {
                            Text("Turn On Phone Control")
                                .font(look.font(.headline))
                                .foregroundStyle(look.inkOnAccentColor)
                                .frame(maxWidth: .infinity, minHeight: 50)
                                .background(look.brandAccentColor, in: RoundedRectangle(cornerRadius: look.radiusControl, style: .continuous))
                        }
                        .buttonStyle(.plain)
                    } else {
                        Button {
                            toggleStandaloneHandsFree()
                        } label: {
                            HStack(spacing: look.spacingSM) {
                                Image(systemName: phoneControl.isSessionActive ? "stop.circle.fill" : "waveform.circle.fill")
                                    .font(look.font(.symbol(17)))
                                Text(phoneControl.isSessionActive ? "Stop Listening" : "Start Listening")
                                    .font(look.font(.headline))
                            }
                            .foregroundStyle(look.inkOnAccentColor)
                            .frame(maxWidth: .infinity, minHeight: 50)
                            .background(
                                phoneControl.isSessionActive ? look.dangerColor : look.brandAccentColor,
                                in: RoundedRectangle(cornerRadius: look.radiusControl, style: .continuous)
                            )
                        }
                        .buttonStyle(.plain)
                    }

                    Button {
                        showPhoneSetupSheet = true
                    } label: {
                        Text(phoneControl.isModelReady ? phoneControl.activeModelSummary : "Download Local Model (Free)")
                            .font(look.font(.callout, weight: .medium))
                            .foregroundStyle(phoneControl.isModelReady ? look.inkSecondaryColor : look.brandAccentColor)
                            .frame(maxWidth: .infinity, minHeight: 36)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(look.spacingLG + 4)
            .frame(maxWidth: 344)
            .background(look.surfaceOverlayColor, in: RoundedRectangle(cornerRadius: look.radiusOuter, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: look.radiusOuter, style: .continuous)
                    .stroke(look.hairlineColor, lineWidth: 1)
            )
            .padding(.horizontal, look.spacingLG)
        }
    }

    private var thisPhoneHeadline: String {
        if phoneControl.isSessionActive {
            return phoneControl.statusLabel.isEmpty ? "Listening" : phoneControl.statusLabel
        }
        if phoneControl.isPairingDeviceHub {
            return "One-Time Permission"
        }
        if phoneControl.isDeviceHubPaired {
            return "Ready"
        }
        return "Control Your iPhone"
    }

    private var thisPhoneSubtitle: String {
        if let problem = phoneControl.problemText, !problem.isEmpty {
            return problem
        }
        if phoneControl.isPairingDeviceHub {
            return "Allows xDive on this iPhone to tap, scroll, and open apps for you."
        }
        if !phoneControl.lastActionText.isEmpty {
            return phoneControl.lastActionText
        }
        if phoneControl.isDeviceHubPaired {
            return "Tap the X orb and tell xDive what to do on your phone."
        }
        return "Let xDive open apps and tap your screen by voice, anywhere on cellular."
    }

    private var connectOnboardingCard: some View {
        ZStack {
            LinearGradient(
                colors: [look.backgroundColor, look.surfaceColor, look.backgroundColor],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
            VStack(spacing: look.spacingLG) {
                XDiveMarkShape()
                    .fill(look.inkColor.opacity(0.18))
                    .frame(width: 56, height: 56)

                VStack(spacing: look.spacingSM) {
                    Text("Connect to your Mac")
                        .font(look.font(.display))
                        .foregroundStyle(look.inkColor)
                        .multilineTextAlignment(.center)

                    Text("Open xdive on your Mac, click Share, then scan the QR code or paste your room link.")
                        .font(look.font(.callout))
                        .foregroundStyle(look.inkSecondaryColor)
                        .multilineTextAlignment(.center)
                }

                VStack(spacing: look.spacingSM) {
                    Button {
                        localNotice = nil
                        showQRScanner = true
                    } label: {
                        HStack(spacing: look.spacingSM) {
                            Image(systemName: "qrcode.viewfinder")
                                .font(look.font(.symbol(17)))
                            Text("Scan Mac QR")
                                .font(look.font(.headline))
                        }
                        .foregroundStyle(look.inkOnAccentColor)
                        .frame(maxWidth: .infinity, minHeight: 48)
                        .background(look.brandAccentColor, in: RoundedRectangle(cornerRadius: look.radiusControl, style: .continuous))
                    }
                    .buttonStyle(.plain)

                    Button {
                        pasteAndJoinFromClipboard()
                    } label: {
                        HStack(spacing: look.spacingSM) {
                            Image(systemName: "doc.on.clipboard")
                                .font(look.font(.symbol(16)))
                            Text("Paste Room Link")
                                .font(look.font(.headline))
                        }
                        .foregroundStyle(look.inkColor)
                        .frame(maxWidth: .infinity, minHeight: 48)
                        .background(look.surfaceRaisedColor, in: RoundedRectangle(cornerRadius: look.radiusControl, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: look.radiusControl, style: .continuous)
                                .stroke(look.hairlineColor, lineWidth: 1)
                        )
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(look.spacingLG + 4)
            .frame(maxWidth: 340)
            .background(look.surfaceOverlayColor, in: RoundedRectangle(cornerRadius: look.radiusOuter, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: look.radiusOuter, style: .continuous)
                    .stroke(look.hairlineColor, lineWidth: 1)
            )
            .padding(.horizontal, look.spacingLG)
        }
    }

    private func captionPill(text: String, isError: Bool) -> some View {
        Text(text)
            .font(look.font(.callout))
            .foregroundStyle(isError ? look.dangerColor : look.inkColor)
            .multilineTextAlignment(.center)
            .lineLimit(3)
            .padding(.horizontal, 14)
            .padding(.vertical, 9)
            .background(look.surfaceOverlayColor, in: Capsule())
            .overlay(
                Capsule()
                    .stroke(isError ? look.dangerColor.opacity(0.6) : look.hairlineColor, lineWidth: 1)
            )
    }

    private var interactiveRoomBackdrop: some View {
        ZStack {
            LinearGradient(
                colors: [look.backgroundColor, look.surfaceColor, look.backgroundColor],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
            VStack(spacing: look.spacingMD) {
                XDiveMarkShape()
                    .fill(look.inkColor.opacity(0.08))
                    .frame(width: 96, height: 96)
                Text(transport.snapshot?.title ?? "Waiting for screen")
                    .font(look.font(.title))
                    .foregroundStyle(look.inkColor.opacity(0.85))
                Text(transport.snapshot?.activeCaption ?? "Tap anywhere to ping or toggle Draw to sketch live.")
                    .font(look.font(.callout))
                    .foregroundStyle(look.inkSecondaryColor)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 36)
                if !transport.actionQueue.isEmpty {
                    Text("\(transport.actionQueue.count) action(s) queued offline")
                        .font(look.font(.caption))
                        .foregroundStyle(look.warningColor)
                }
            }
        }
    }

    private var topBar: some View {
        HStack(spacing: look.spacingSM) {
            // Custom 2-mode pill: This iPhone (standalone) <-> Mac / Room
            HStack(spacing: 2) {
                modeSegmentButton(mode: .thisPhone, label: "iPhone")
                modeSegmentButton(mode: .macRoom, label: "Mac")
            }
            .padding(3)
            .frame(height: look.topBarHeight)
            .background(look.surfaceOverlayColor, in: Capsule())
            .overlay(Capsule().stroke(look.hairlineColor, lineWidth: 1))

            Button {
                if stageMode == .thisPhone {
                    showPhoneSetupSheet = true
                } else {
                    showJoinSheet = true
                }
            } label: {
                HStack(spacing: 6) {
                    Circle()
                        .fill(wakeStatusColor)
                        .frame(width: 7, height: 7)
                    Text(wakeStatusLabel)
                        .font(look.font(.caption, weight: .semibold))
                        .foregroundStyle(look.inkColor)
                        .lineLimit(1)
                }
                .padding(.horizontal, 10)
                .frame(height: look.topBarHeight)
                .background(look.surfaceOverlayColor, in: Capsule())
                .overlay(Capsule().stroke(look.hairlineColor, lineWidth: 1))
            }
            .buttonStyle(.plain)

            if stageMode == .macRoom && !activePeers.isEmpty {
                PeerPresenceStrip(peers: activePeers, maxVisible: 3) {
                    showPeersSheet = true
                }
                .padding(.horizontal, 6)
                .frame(height: look.topBarHeight)
                .background(look.surfaceOverlayColor, in: Capsule())
                .overlay(Capsule().stroke(look.hairlineColor, lineWidth: 1))
            }

            Spacer()

            Button {
                if stageMode == .thisPhone {
                    showPhoneSetupSheet = true
                } else {
                    showMoreSheet = true
                }
            } label: {
                Image(systemName: stageMode == .thisPhone ? "slider.horizontal.3" : "ellipsis")
                    .font(look.font(.symbol(14)))
                    .foregroundStyle(look.inkColor)
                    .frame(width: look.topBarHeight, height: look.topBarHeight)
                    .background(look.surfaceOverlayColor, in: Circle())
                    .overlay(Circle().stroke(look.hairlineColor, lineWidth: 1))
            }
            .buttonStyle(.plain)
            .accessibilityLabel(stageMode == .thisPhone ? "Phone control setup" : "More room controls")
        }
    }

    private func modeSegmentButton(mode: StageMode, label: String) -> some View {
        let selected = stageMode == mode
        return Button {
            stageMode = mode
        } label: {
            Text(label)
                .font(look.font(.caption, weight: .semibold))
                .foregroundStyle(selected ? look.inkOnAccentColor : look.inkSecondaryColor)
                .padding(.horizontal, 10)
                .frame(height: look.topBarHeight - 6)
                .background(selected ? look.brandAccentColor : Color.clear, in: Capsule())
        }
        .buttonStyle(.plain)
    }

    private var bottomDock: some View {
        HStack(spacing: look.spacingSM) {
            if stageMode == .thisPhone {
                dockButton(
                    symbol: "house",
                    label: "Home",
                    isActive: false
                ) {
                    Task { await phoneControl.handleUtterance("Go Home") }
                }

                Button {
                    toggleVoiceCapture()
                } label: {
                    XDiveOrbView(
                        state: currentOrbState,
                        voiceLevel: voiceCapture.isListening ? voiceCapture.voiceLevel : 0.0,
                        diameter: 56,
                        showWaveformRing: true
                    )
                }
                .buttonStyle(.plain)
                .accessibilityLabel(voiceCapture.isListening ? "Stop voice" : "Talk live")

                dockButton(
                    symbol: "slider.horizontal.3",
                    label: "Settings",
                    isActive: false
                ) {
                    showPhoneSetupSheet = true
                }
            } else {
                dockButton(
                    symbol: isDrawingEnabled ? "pencil.tip.crop.circle.fill" : "pencil.tip.crop.circle",
                    label: "Draw",
                    isActive: isDrawingEnabled
                ) {
                    isDrawingEnabled.toggle()
                }

                dockButton(
                    symbol: "cursorarrow.motionlines",
                    label: "Pull Cursor",
                    isActive: activeHandoff != nil
                ) {
                    Task {
                        await transport.emitCursorHandoff(
                            toDeviceID: transport.deviceID,
                            fromEdge: .right,
                            toEdge: .left,
                            normalizedY: 0.48,
                            targetXNorm: 0.50,
                            targetYNorm: 0.52,
                            velocityPtS: 1520.0
                        )
                    }
                }

                Button {
                    toggleVoiceCapture()
                } label: {
                    XDiveOrbView(
                        state: currentOrbState,
                        voiceLevel: voiceCapture.isListening ? voiceCapture.voiceLevel : 0.0,
                        diameter: 56,
                        showWaveformRing: true
                    )
                }
                .buttonStyle(.plain)
                .accessibilityLabel(voiceCapture.isListening ? "Stop voice" : "Talk live")

                dockButton(
                    symbol: transport.talkAndReadEnabled ? "speaker.slash.fill" : "speaker.wave.2.fill",
                    label: "Read",
                    isActive: transport.talkAndReadEnabled
                ) {
                    transport.toggleTalkAndRead()
                }

                dockButton(
                    symbol: "link.badge.plus",
                    label: "Join",
                    isActive: false
                ) {
                    showJoinSheet = true
                }
            }
        }
        .padding(.horizontal, look.spacingSM)
        .padding(.vertical, 6)
        .background(look.surfaceOverlayColor, in: RoundedRectangle(cornerRadius: look.radiusOuter + 6, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: look.radiusOuter + 6, style: .continuous)
                .stroke(look.hairlineColor, lineWidth: 1)
        )
    }

    private func dockButton(symbol: String, label: String, isActive: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 2) {
                Image(systemName: symbol)
                    .font(look.font(.symbol(16)))
                    .foregroundStyle(isActive ? look.brandAccentColor : look.inkColor)
                Text(label)
                    .font(look.font(.micro))
                    .foregroundStyle(isActive ? look.brandAccentColor : look.inkSecondaryColor)
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity, minHeight: look.minTapTarget)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private var moreSheet: some View {
        sheetContainer(title: "Room Controls") {
            VStack(spacing: look.spacingSM) {
                sheetRow(
                    symbol: transport.talkAndReadEnabled ? "speaker.slash.fill" : "speaker.wave.2.fill",
                    title: "Talk & Read",
                    subtitle: transport.talkAndReadEnabled ? "Replies muted, mic & screen stay live" : "Spoken replies active"
                ) {
                    transport.toggleTalkAndRead()
                }
                sheetRow(
                    symbol: isInkPinned ? "pin.fill" : "pin",
                    title: isInkPinned ? "Pinned ink" : "Ephemeral ink (4.5s fade)",
                    subtitle: "Choose whether sketches stay visible on the shared screen"
                ) {
                    isInkPinned.toggle()
                }
                sheetRow(
                    symbol: "arrow.right.to.line",
                    title: "Send Cursor to Host",
                    subtitle: "Triggers the reverse 520 ms bezel handoff"
                ) {
                    showMoreSheet = false
                    Task {
                        await transport.emitCursorHandoff(
                            toDeviceID: "host",
                            fromEdge: .left,
                            toEdge: .right,
                            normalizedY: 0.42,
                            targetXNorm: 0.88,
                            targetYNorm: 0.42,
                            velocityPtS: 1640.0
                        )
                    }
                }
                sheetRow(
                    symbol: "applewatch.radiowaves.left.and.right",
                    title: "Mint 6-char Watch Pair Code",
                    subtitle: mintedPairCode.map { "Code: \($0)" } ?? "Pair a standalone watch without account login"
                ) {
                    Task {
                        if let minted = try? await transport.mintWatchPairCode() {
                            mintedPairCode = minted.code
                        } else {
                            mintedPairCode = "Offline"
                        }
                    }
                }
                sheetRow(
                    symbol: "checkmark.shield",
                    title: "Test Confirm Card",
                    subtitle: "Preview the full-text approval card"
                ) {
                    showMoreSheet = false
                    if var snap = transport.snapshot {
                        snap.pendingConfirm = ConfirmActionItem(
                            id: UUID().uuidString,
                            actorID: activePeers.first?.id ?? "peer-1",
                            actorLabel: activePeers.first?.displayName ?? "Room Peer",
                            summary: "Publish the updated room layout to your shared workspace link for everyone currently joined?",
                            risk: "low"
                        )
                        transport.loadSnapshot(snap)
                    }
                }
                if !transport.actionQueue.isEmpty {
                    sheetRow(
                        symbol: "trash",
                        title: "Clear Queued Actions (\(transport.actionQueue.count))",
                        subtitle: "Removes unsent offline actions from this device"
                    ) {
                        transport.clearOfflineQueue()
                    }
                }
                sheetRow(
                    symbol: "xmark.circle",
                    title: "End Share",
                    subtitle: "Revokes room links and clears live frames immediately",
                    isDanger: true
                ) {
                    showMoreSheet = false
                    Task { await transport.revokeAndLeave() }
                }
            }
        }
    }

    private var peersSheet: some View {
        sheetContainer(title: "In This Room (\(activePeers.count))") {
            VStack(spacing: look.spacingSM) {
                ForEach(activePeers) { peer in
                    let accent = look.color(fromCSS: peer.accentCSS)
                    HStack(spacing: look.spacingMD) {
                        ZStack {
                            Circle()
                                .fill(accent.opacity(0.20))
                                .frame(width: 36, height: 36)
                            Text(peer.monogram)
                                .font(look.font(.caption, weight: .bold))
                                .foregroundStyle(look.inkColor)
                        }
                        VStack(alignment: .leading, spacing: 2) {
                            Text(peer.displayName)
                                .font(look.font(.headline))
                                .foregroundStyle(look.inkColor)
                            let meta = [peer.harnessLabel, peer.modelLabel].compactMap { $0 }.joined(separator: " · ")
                            Text(meta.isEmpty ? peer.kind.rawValue : meta)
                                .font(look.font(.caption))
                                .foregroundStyle(look.inkSecondaryColor)
                        }
                        Spacer()
                        Text(peer.permission.rawValue.capitalized)
                            .font(look.font(.micro))
                            .foregroundStyle(look.inkSecondaryColor)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .background(look.surfaceRaisedColor, in: Capsule())
                    }
                    .padding(look.spacingMD)
                    .background(look.surfaceColor, in: RoundedRectangle(cornerRadius: look.radiusInner, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: look.radiusInner, style: .continuous)
                            .stroke(look.hairlineColor, lineWidth: 1)
                    )
                }

                VStack(alignment: .leading, spacing: look.spacingSM) {
                    Text("Send a quick steer")
                        .font(look.font(.caption, weight: .semibold))
                        .foregroundStyle(look.inkSecondaryColor)
                    HStack(spacing: look.spacingSM) {
                        TextField("Tell peers what to do", text: $voiceSteerDraft)
                            .font(look.font(.body))
                            .foregroundStyle(look.inkColor)
                            .padding(.horizontal, 12)
                            .frame(minHeight: look.minTapTarget)
                            .background(look.surfaceRaisedColor, in: RoundedRectangle(cornerRadius: look.radiusControl, style: .continuous))
                        Button {
                            let text = voiceSteerDraft.trimmingCharacters(in: .whitespacesAndNewlines)
                            guard !text.isEmpty else { return }
                            voiceSteerDraft = ""
                            Task { await transport.sendActorSteer(targetIDs: nil, text: text, modality: "text") }
                        } label: {
                            Text("Send")
                                .font(look.font(.headline))
                                .foregroundStyle(look.inkOnAccentColor)
                                .padding(.horizontal, 16)
                                .frame(minHeight: look.minTapTarget)
                                .background(look.brandAccentColor, in: RoundedRectangle(cornerRadius: look.radiusControl, style: .continuous))
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.top, look.spacingSM)
            }
        }
    }

    private var joinSheet: some View {
        sheetContainer(title: "Join or Pair") {
            VStack(alignment: .leading, spacing: look.spacingMD) {
                Button {
                    showJoinSheet = false
                    localNotice = nil
                    showQRScanner = true
                } label: {
                    HStack(spacing: look.spacingSM) {
                        Image(systemName: "qrcode.viewfinder")
                            .font(look.font(.symbol(17)))
                        Text("Scan Mac QR")
                            .font(look.font(.headline))
                    }
                    .foregroundStyle(look.inkOnAccentColor)
                    .frame(maxWidth: .infinity, minHeight: 48)
                    .background(look.brandAccentColor, in: RoundedRectangle(cornerRadius: look.radiusControl, style: .continuous))
                }
                .buttonStyle(.plain)

                Text("Paste a fragment room link (#t= and #k= only) or enter a 6-character pair code.")
                    .font(look.font(.callout))
                    .foregroundStyle(look.inkSecondaryColor)

                TextField("https://join.goxdive.com/r/...#t=...&k=...", text: $joinLinkInput)
                    .font(look.font(.mono))
                    .foregroundStyle(look.inkColor)
                    .padding(.horizontal, 12)
                    .frame(minHeight: look.minTapTarget)
                    .background(look.surfaceRaisedColor, in: RoundedRectangle(cornerRadius: look.radiusControl, style: .continuous))

                Button {
                    joinErrorText = nil
                    let raw = joinLinkInput
                    Task {
                        do {
                            try await transport.join(linkString: raw)
                            showJoinSheet = false
                        } catch {
                            joinErrorText = error.localizedDescription
                        }
                    }
                } label: {
                    Text("Join Room Link")
                        .font(look.font(.headline))
                        .foregroundStyle(look.inkOnAccentColor)
                        .frame(maxWidth: .infinity, minHeight: look.minTapTarget)
                        .background(look.brandAccentColor, in: RoundedRectangle(cornerRadius: look.radiusControl, style: .continuous))
                }
                .buttonStyle(.plain)

                Text("6-character pair code")
                    .font(look.font(.caption, weight: .semibold))
                    .foregroundStyle(look.inkSecondaryColor)
                    .padding(.top, look.spacingSM)

                HStack(spacing: look.spacingSM) {
                    TextField("ABC123", text: $pairCodeInput)
                        .font(look.font(.mono))
                        .foregroundStyle(look.inkColor)
                        .padding(.horizontal, 12)
                        .frame(minHeight: look.minTapTarget)
                        .background(look.surfaceRaisedColor, in: RoundedRectangle(cornerRadius: look.radiusControl, style: .continuous))

                    Button {
                        joinErrorText = nil
                        let code = pairCodeInput
                        Task {
                            do {
                                let redeemed = try await transport.redeemWatchPairCode(code, origin: hostConfig.defaultJoinOrigin)
                                if let url = URL(string: redeemed.originURL) {
                                    await transport.connect(roomID: redeemed.roomID, origin: url, bearerToken: redeemed.watchRoomToken)
                                }
                                showJoinSheet = false
                            } catch {
                                joinErrorText = error.localizedDescription
                            }
                        }
                    } label: {
                        Text("Pair")
                            .font(look.font(.headline))
                            .foregroundStyle(look.inkColor)
                            .padding(.horizontal, 18)
                            .frame(minHeight: look.minTapTarget)
                            .background(look.surfaceRaisedColor, in: RoundedRectangle(cornerRadius: look.radiusControl, style: .continuous))
                            .overlay(
                                RoundedRectangle(cornerRadius: look.radiusControl, style: .continuous)
                                    .stroke(look.hairlineColor, lineWidth: 1)
                            )
                    }
                    .buttonStyle(.plain)
                }

                if let joinErrorText {
                    Text(joinErrorText)
                        .font(look.font(.caption))
                        .foregroundStyle(look.dangerColor)
                }

                Text("Active route: \(transport.activeRoute?.label ?? "Not connected") · \(transport.lastPathSignature)")
                    .font(look.font(.caption))
                    .foregroundStyle(look.inkSecondaryColor)
            }
        }
    }

    private func sheetContainer<Content: View>(title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: look.spacingMD) {
            HStack {
                Text(title)
                    .font(look.font(.title))
                    .foregroundStyle(look.inkColor)
                Spacer()
                Button {
                    showMoreSheet = false
                    showJoinSheet = false
                    showPeersSheet = false
                } label: {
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
                content()
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(look.spacingLG)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(look.backgroundColor.ignoresSafeArea())
    }

    private func sheetRow(symbol: String, title: String, subtitle: String, isDanger: Bool = false, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: look.spacingMD) {
                Image(systemName: symbol)
                    .font(look.font(.symbol(17)))
                    .foregroundStyle(isDanger ? look.dangerColor : look.inkColor)
                    .frame(width: 28)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(look.font(.headline))
                        .foregroundStyle(isDanger ? look.dangerColor : look.inkColor)
                    Text(subtitle)
                        .font(look.font(.caption))
                        .foregroundStyle(look.inkSecondaryColor)
                }
                Spacer()
            }
            .padding(look.spacingMD)
            .frame(maxWidth: .infinity, minHeight: look.minTapTarget, alignment: .leading)
            .background(look.surfaceColor, in: RoundedRectangle(cornerRadius: look.radiusInner, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: look.radiusInner, style: .continuous)
                    .stroke(look.hairlineColor, lineWidth: 1)
            )
        }
        .buttonStyle(.plain)
    }

    private func triggerHandoffVisual(_ event: CursorHandoffEvent) {
        activeHandoff = event
        activeHandoffStart = Date()
        CursorHandoffHaptics.shared.playHandoff(reduceMotion: reduceMotion)
    }

    private func toggleStandaloneHandsFree() {
        localNotice = nil
        voiceCapture.clearError()
        if phoneControl.isSessionActive || voiceCapture.isListening {
            voiceCapture.cancelListening()
            transport.setMicLive(false)
            WatchFeelCatalog.shared.trigger(id: "xdive-barge-in-paused")
            Task { await phoneControl.stopSession() }
            return
        }
        WatchFeelCatalog.shared.trigger(id: "xdive-peer-arrived")
        Task {
            await phoneControl.startSession()
            guard phoneControl.isSessionActive else { return }
            voiceCapture.startContinuousListening(
                onPartial: { partial in
                    Task { await phoneControl.handlePartial(partial) }
                },
                onUtterance: { utterance in
                    Task { await phoneControl.handleUtterance(utterance) }
                }
            )
        }
    }

    private func toggleVoiceCapture() {
        if stageMode == .thisPhone {
            toggleStandaloneHandsFree()
            return
        }
        localNotice = nil
        voiceCapture.clearError()
        if voiceCapture.isListening {
            voiceCapture.stopListening()
            transport.setMicLive(false)
            WatchFeelCatalog.shared.trigger(id: "xdive-barge-in-paused")
            return
        }
        WatchFeelCatalog.shared.trigger(id: "xdive-peer-arrived")
        if transport.phase == .connected {
            Task { await transport.claimAttentionHere() }
        }
        voiceCapture.startListening { finalText in
            transport.setMicLive(false)
            Task {
                await transport.sendActorSteer(targetIDs: nil, text: finalText, modality: "voice")
            }
        }
    }

    private func handleScannedRoomLink(_ raw: String) {
        localNotice = nil
        joinErrorText = nil
        Task {
            do {
                try await transport.join(linkString: raw)
            } catch {
                localNotice = error.localizedDescription
                joinErrorText = error.localizedDescription
                joinLinkInput = raw
                showJoinSheet = true
            }
        }
    }

    private func pasteAndJoinFromClipboard() {
        localNotice = nil
        #if os(iOS)
        guard let raw = UIPasteboard.general.string?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty else {
            localNotice = "Copy a room link from your Mac first."
            showJoinSheet = true
            return
        }
        joinLinkInput = raw
        Task {
            do {
                try await transport.join(linkString: raw)
            } catch {
                joinErrorText = error.localizedDescription
                showJoinSheet = true
            }
        }
        #else
        showJoinSheet = true
        #endif
    }

    private var activeCaptionBanner: (text: String, isError: Bool)? {
        if let err = voiceCapture.permissionError, !err.isEmpty {
            return (err, true)
        }
        if stageMode == .thisPhone {
            if let problem = phoneControl.problemText, !problem.isEmpty {
                return (problem, true)
            }
            if voiceCapture.isListening {
                let live = voiceCapture.liveTranscript.trimmingCharacters(in: .whitespacesAndNewlines)
                if !live.isEmpty {
                    return (live, false)
                }
                if !phoneControl.statusLabel.isEmpty {
                    return ("\(phoneControl.statusLabel)...", false)
                }
                return ("Listening hands-free...", false)
            }
            if !phoneControl.heardText.isEmpty {
                return ("Heard: '\(phoneControl.heardText)'", false)
            }
        }
        if voiceCapture.isListening {
            let live = voiceCapture.liveTranscript.trimmingCharacters(in: .whitespacesAndNewlines)
            return (live.isEmpty ? "Listening..." : live, false)
        }
        if let localNotice, !localNotice.isEmpty {
            return (localNotice, false)
        }
        if let notice = transport.lastDeliveryNotice, !notice.isEmpty {
            return (notice, false)
        }
        return nil
    }

    private var activePeers: [RoomPeer] {
        let roomPeers = transport.snapshot?.peers ?? []
        return roomPeers.isEmpty ? transport.catalogPeers : roomPeers
    }

    private var currentOrbState: XDiveOrbState {
        if activeHandoff != nil { return .handoff }
        if stageMode == .thisPhone {
            if phoneControl.phase == .confirming { return .confirming }
            if voiceCapture.isListening || phoneControl.isSessionActive { return .speaking }
            return .idle
        }
        if transport.snapshot?.pendingConfirm != nil { return .confirming }
        if voiceCapture.isListening || transport.isMicLive { return .speaking }
        if activePeers.contains(where: { $0.presence == .speaking }) { return .listening }
        return .idle
    }

    private var wakeStatusLabel: String {
        if stageMode == .thisPhone {
            if phoneControl.isSessionActive {
                return phoneControl.statusLabel.isEmpty ? "Listening" : phoneControl.statusLabel
            }
            if phoneControl.isPairingDeviceHub {
                return "Pairing"
            }
            if phoneControl.isDeviceHubPaired {
                return phoneControl.isDeviceHubConnected ? "Live" : "Ready"
            }
            return "Set up"
        }
        switch transport.phase {
        case .idle: return "Not connected"
        case .connecting: return "Connecting"
        case .reconnecting: return "Reconnecting"
        case .offline: return "Offline"
        case .revoked: return "Ended"
        case .connected: return transport.snapshot?.wakeState.label ?? "Live"
        }
    }

    private var wakeStatusColor: Color {
        if stageMode == .thisPhone {
            if phoneControl.isSessionActive || phoneControl.isDeviceHubPaired { return look.successColor }
            if phoneControl.isPairingDeviceHub { return look.warningColor }
            if phoneControl.runnerReachable && phoneControl.isRunnerPaired { return look.successColor }
            return look.warningColor
        }
        switch transport.phase {
        case .idle: return look.inkSecondaryColor
        case .connecting, .reconnecting: return look.warningColor
        case .offline, .revoked: return look.dangerColor
        case .connected:
            switch transport.snapshot?.wakeState {
            case .awakeUnlocked: return look.successColor
            case .awakeLocked, .waking: return look.warningColor
            case .sleeping, .offline: return look.dangerColor
            case .none: return look.successColor
            }
        }
    }
}
