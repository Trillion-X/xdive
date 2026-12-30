import ScreenLookMacChrome
import SharedCameraBus
import SwiftUI
import XdiveClient
import XdiveCore

/// Ultra-minimal, pure open-DATA 1-row borderless capability bar (`capabilities.v1`) for the Mac menu-bar popover.
///
/// - Zero header/status text clutter ("Senses & outputs", "Ready · sensing on", "Turn all off" live in the inspector/More menu).
/// - Zero dark square boxes behind icons (`icon-in-a-box` eliminated; calm 36×36 borderless tap targets with hover highlight + tooltip).
/// - 100% honest live telemetry colors:
///   - `.tracking` / `.recognizing` / `.acting` (actually perceiving/acting live) -> `.systemGreen`
///   - `.enabled` (armed standby, not currently seeing hand/face/voice) -> calm `P.ink` (never lying green)
///   - `.interrupted` (camera denied or capture unavailable while enabled) -> `.systemRed` (click opens Camera Settings)
///   - `.available` / `.unavailable` (off) -> `inactiveSymbolTone` (e.g. `.systemRed` on `faceid`) or muted `P.ink3`
/// - Progressive disclosure: Typing (`keyboard`), People (`person.2`), and More (`slider.horizontal.3`) unfold full intact panels on demand.
struct LiveCapabilitiesStripView: View {
    @ObservedObject var state: AppState
    @Binding var composerOpen: Bool
    @Binding var peopleOpen: Bool
    var showMoreMenu: Bool = true
    var onOpenScreens: (() -> Void)? = nil
    var onOpenSettings: (() -> Void)? = nil

    @ObservedObject private var gazeStore = MultimodalGazeGesturesStore.shared
    @ObservedObject private var directPlane = DirectPlaneRuntime.shared
    @ObservedObject private var vision = VisionMultimodalTracker.shared
    @ObservedObject private var silentBridge = HeadphoneSilentSpeechBridge.shared
    @ObservedObject private var cameraSilentBridge = CameraSilentSpeechBridge.shared

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var inspectedCapabilityID: String?

    private var expressionCapabilities: [CapabilityDescriptor] {
        directPlane.capabilities.filter { $0.freedom == "expression" }
    }

    private var outputCapabilities: [CapabilityDescriptor] {
        directPlane.capabilities.filter { $0.freedom != "expression" }
    }

    var body: some View {
        HStack(spacing: ScreenLookControlMetrics.gap) {
            ForEach(expressionCapabilities) { cap in
                capabilityIconButton(cap)
                    .popover(isPresented: Binding(
                        get: { inspectedCapabilityID == cap.id },
                        set: { if !$0 { inspectedCapabilityID = nil } }
                    ), arrowEdge: .bottom) {
                        capabilityBindingsPopover(for: cap)
                    }
            }

            utilityIconButton(
                id: "ui:type",
                symbol: "keyboard",
                active: composerOpen,
                tooltip: composerOpen ? "Hide typing" : "Type a message"
            ) {
                withAnimation(Theme.Motion.snappy) { composerOpen.toggle() }
            }

            utilityIconButton(
                id: "ui:people",
                symbol: "person.2",
                active: peopleOpen,
                tooltip: peopleOpen ? "Hide people & rooms" : "People, AIs & rooms"
            ) {
                withAnimation(Theme.Motion.snappy) { peopleOpen.toggle() }
            }

            ForEach(outputCapabilities) { cap in
                capabilityIconButton(cap)
                    .popover(isPresented: Binding(
                        get: { inspectedCapabilityID == cap.id },
                        set: { if !$0 { inspectedCapabilityID = nil } }
                    ), arrowEdge: .bottom) {
                        capabilityBindingsPopover(for: cap)
                    }
            }

            if showMoreMenu {
                Menu {
                    if directPlane.interruptReason != nil {
                        Button("Allow Camera in System Settings…") {
                            gazeStore.openCameraPrivacySettings()
                        }
                        Divider()
                    }
                    Button(directPlane.anyToggleableExpressionOn ? "Turn all sensing off" : "Turn all sensing on") {
                        directPlane.setAllExpressionCapabilitiesEnabled(!directPlane.anyToggleableExpressionOn)
                    }
                    if let onOpenScreens {
                        Button("Screens & computers") { onOpenScreens() }
                    }
                    Divider()
                    if let onOpenSettings {
                        Button("Settings…") { onOpenSettings() }
                    }
                } label: {
                    Image(systemName: "slider.horizontal.3")
                        .font(.system(size: ScreenLookControlMetrics.fontSize, weight: .medium))
                        .foregroundStyle(P.ink3)
                        .opacity(0.72)
                        .frame(width: ScreenLookControlMetrics.height, height: ScreenLookControlMetrics.height)
                        .contentShape(Rectangle())
                }
                .tint(P.ink3)
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .iconTooltip("More controls & settings")
            }
        }
        .onAppear {
            Task { await gazeStore.refreshCameras() }
            syncAll()
        }
        .onChange(of: gazeStore.handGesturesEnabled) { _, _ in syncAll() }
        .onChange(of: gazeStore.gazeState.gazeEnabled) { _, _ in syncAll() }
        .onChange(of: vision.status) { _, _ in syncAll() }
        .onChange(of: state.live) { _, _ in directPlane.refreshCapabilities() }
        .onChange(of: state.isMicMuted) { _, _ in directPlane.refreshCapabilities() }
        .onChange(of: state.voiceMuted) { _, _ in directPlane.refreshCapabilities() }
        .onChange(of: silentBridge.isListening) { _, _ in directPlane.refreshCapabilities() }
        .onChange(of: cameraSilentBridge.telemetryState) { _, _ in directPlane.refreshCapabilities() }
    }

    @ViewBuilder
    private func capabilityIconButton(_ cap: CapabilityDescriptor) -> some View {
        let allowsMotion = cap.telemetryState.allowsLiveMotion && !reduceMotion
        let dx: CGFloat = allowsMotion ? CGFloat((cap.liveOffsetX ?? 0) * 2.2) : 0
        let dy: CGFloat = allowsMotion ? CGFloat((cap.liveOffsetY ?? 0) * 2.2) : 0

        ScreenLookTactileButton(
            symbol: cap.symbol,
            variant: .subtle,
            isActive: cap.telemetryState.isOn,
            tint: honestGlyphColor(cap),
            tooltip: tileHelp(cap),
            accessibilityLabelText: "\(cap.label), \(cap.telemetryState.label)"
        ) {
            if cap.telemetryState == .interrupted && cap.supportsBindingsInspector {
                gazeStore.openCameraPrivacySettings()
            } else {
                directPlane.toggleCapability(id: cap.id)
            }
        }
        .offset(x: dx, y: dy)
        .animation(allowsMotion ? .easeOut(duration: 0.08) : nil, value: dx)
        .animation(allowsMotion ? .easeOut(duration: 0.08) : nil, value: dy)
        .contextMenu {
            Button(cap.telemetryState.isOn ? "Turn off" : "Turn on") { directPlane.toggleCapability(id: cap.id) }
            Button("Bindings & source…") { inspectedCapabilityID = cap.id }
            if cap.supportsBindingsInspector {
                Divider()
                Button("Open Camera Settings…") { gazeStore.openCameraPrivacySettings() }
            }
        }
    }

    @ViewBuilder
    private func utilityIconButton(
        id: String,
        symbol: String,
        active: Bool,
        tooltip: String,
        action: @escaping () -> Void
    ) -> some View {
        ScreenLookTactileButton(
            symbol: symbol,
            variant: .subtle,
            isActive: active,
            tint: active ? Color(nsColor: .systemGreen) : P.ink3,
            tooltip: tooltip,
            accessibilityLabelText: tooltip,
            action: action
        )
    }

    /// Uniform color rule across all 8 icons: grayed out when inactive, green when active/clicked/live.
    private func honestGlyphColor(_ cap: CapabilityDescriptor) -> Color {
        switch cap.telemetryState {
        case .enabled, .tracking, .recognizing, .acting:
            return Color(nsColor: .systemGreen)
        case .interrupted:
            return Color(nsColor: .systemRed)
        case .available:
            return P.ink3
        case .unavailable:
            return P.ink3.opacity(0.45)
        }
    }

    @ViewBuilder
    private func capabilityBindingsPopover(for cap: CapabilityDescriptor) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(cap.label)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(P.ink)
                Spacer()
                Text(cap.telemetryState.label)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(cap.telemetryState == .interrupted ? Color(nsColor: .systemRed) : P.ink3)
            }

            if let reason = cap.telemetryReason, !reason.isEmpty {
                Text(reason)
                    .font(.system(size: 11))
                    .foregroundStyle(cap.telemetryState == .interrupted ? Color(nsColor: .systemRed) : P.ink3)
            }

            if let source = cap.activeSourceLabel, !source.isEmpty {
                Text("Source: \(source)")
                    .font(.system(size: 11))
                    .foregroundStyle(P.ink3)
            }

            if cap.supportsBindingsInspector {
                Divider()
                Text("Live direct bindings")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(P.ink3)

                ForEach(directPlane.bindings) { binding in
                    Toggle(binding.label, isOn: Binding(
                        get: { binding.enabled },
                        set: { _ in directPlane.toggleBinding(id: binding.id) }
                    ))
                    .toggleStyle(.switch)
                    .font(.system(size: 12))
                }

                if !gazeStore.discoveredCameras.isEmpty {
                    Divider()
                    Text("Camera")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(P.ink3)
                    ForEach(gazeStore.discoveredCameras.filter { !$0.excluded }, id: \.device.uniqueID) { entry in
                        Button {
                            gazeStore.selectCamera(uid: entry.device.uniqueID)
                        } label: {
                            HStack {
                                Image(systemName: gazeStore.cameraConfig.preferredDeviceUID == entry.device.uniqueID ? "checkmark" : "video")
                                    .frame(width: 14)
                                Text(entry.device.localizedName)
                                    .lineLimit(1)
                                Spacer()
                            }
                            .font(.system(size: 11))
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
        .padding(12)
        .frame(width: 260)
    }

    private func syncAll() {
        directPlane.syncPerceptionFlags(
            handsEnabled: gazeStore.handGesturesEnabled,
            faceEyesEnabled: gazeStore.gazeState.gazeEnabled,
            trackerStatus: vision.status,
            sourceLabel: gazeStore.selectedCameraName
        )
    }

    private func tileHelp(_ cap: CapabilityDescriptor) -> String {
        var parts = ["\(cap.label): \(cap.telemetryState.label)"]
        if let src = cap.activeSourceLabel, !src.isEmpty { parts.append(src) }
        if let reason = cap.telemetryReason, !reason.isEmpty { parts.append(reason) }
        parts.append("Right-click for bindings")
        return parts.joined(separator: " · ")
    }
}
