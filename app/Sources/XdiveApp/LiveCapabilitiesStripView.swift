import ScreenLookMacChrome
import SharedCameraBus
import SwiftUI
import XdiveClient
import XdiveCore

/// Pure Open-DATA Live Capabilities Strip (`capabilities.v1`) for the Mac menu-bar surface.
///
/// Zero hardcoded capability IDs, zero hardcoded labels, zero `switch cap.kind`:
/// renders 100% dynamically from `DirectPlaneRuntime.shared.capabilities` across all 4 Freedoms
/// (`expression`, `perception`, `action`, `participation`) with 7 honest live telemetry states
/// (zero fake decorative motion when `.enabled` and idle) and plain `Turn all on` / `Turn all off`.
struct LiveCapabilitiesStripView: View {
    @ObservedObject var state: AppState
    @ObservedObject private var gazeStore = MultimodalGazeGesturesStore.shared
    @ObservedObject private var directPlane = DirectPlaneRuntime.shared
    @ObservedObject private var vision = VisionMultimodalTracker.shared
    @ObservedObject private var silentBridge = HeadphoneSilentSpeechBridge.shared
    @ObservedObject private var cameraSilentBridge = CameraSilentSpeechBridge.shared

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var inspectedCapabilityID: String?

    private var liveStatusText: String? {
        if let reason = directPlane.interruptReason, !reason.isEmpty {
            return reason
        }
        if directPlane.capabilities.contains(where: { $0.telemetryState == .acting }) {
            let ms = max(1, Int(directPlane.lastLatencyMs.rounded()))
            return "Direct control · \(ms) ms · Esc×2 to stop"
        }
        if let tracking = directPlane.capabilities.first(where: { $0.telemetryState == .tracking }) {
            if let src = tracking.activeSourceLabel, !src.isEmpty {
                return "Tracking · \(src)"
            }
            return "Tracking live"
        }
        if directPlane.anyToggleableExpressionOn {
            return "Ready · sensing on"
        }
        return nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text("Senses & outputs")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(P.ink3)

                if let status = liveStatusText {
                    Text(status)
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(directPlane.interruptReason != nil ? P.cutaway : P.ink3)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }

                Spacer(minLength: 4)

                Button {
                    directPlane.setAllExpressionCapabilitiesEnabled(!directPlane.anyToggleableExpressionOn)
                } label: {
                    let anyOn = directPlane.anyToggleableExpressionOn
                    Text(anyOn ? "Turn all off" : "Turn all on")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(anyOn ? P.ink : P.canopy)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(
                            Capsule().fill(anyOn ? P.hairline.opacity(0.65) : P.canopy.opacity(0.14))
                        )
                }
                .buttonStyle(.plain)
            }

            HStack(spacing: 6) {
                ForEach(directPlane.capabilities) { cap in
                    capabilityTile(cap)
                        .popover(isPresented: Binding(
                            get: { inspectedCapabilityID == cap.id },
                            set: { if !$0 { inspectedCapabilityID = nil } }
                        ), arrowEdge: .bottom) {
                            capabilityBindingsPopover(for: cap)
                        }
                }
            }
        }
        .padding(.vertical, 4)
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
    private func capabilityTile(_ cap: CapabilityDescriptor) -> some View {
        let isOn = cap.telemetryState.isOn
        let allowsMotion = cap.telemetryState.allowsLiveMotion && !reduceMotion
        let dx: CGFloat = allowsMotion ? CGFloat((cap.liveOffsetX ?? 0) * 2.2) : 0
        let dy: CGFloat = allowsMotion ? CGFloat((cap.liveOffsetY ?? 0) * 2.2) : 0
        let glyphColor: Color = isOn ? Color(nsColor: .systemGreen) : inactiveGlyphColor(cap)

        Button {
            directPlane.toggleCapability(id: cap.id)
        } label: {
            VStack(spacing: 4) {
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .fill(colorScheme == .dark ? Color.white.opacity(0.07) : Color.black.opacity(0.05))
                    .frame(width: 32, height: 32)
                    .overlay {
                        Image(systemName: cap.symbol)
                            .font(.system(size: 14, weight: .medium))
                            .foregroundStyle(glyphColor)
                            .offset(x: dx, y: dy)
                            .animation(allowsMotion ? .easeOut(duration: 0.08) : nil, value: dx)
                            .animation(allowsMotion ? .easeOut(duration: 0.08) : nil, value: dy)
                    }
                    .frame(width: 36, height: 36)

                Text(cap.label)
                    .font(.system(size: 10, weight: isOn ? .semibold : .regular))
                    .foregroundStyle(isOn ? P.ink : P.ink3)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            .frame(maxWidth: .infinity)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(tileHelp(cap))
        .contextMenu {
            Button(isOn ? "Turn off" : "Turn on") { directPlane.toggleCapability(id: cap.id) }
            Button("Bindings & source...") { inspectedCapabilityID = cap.id }
            if cap.supportsBindingsInspector {
                Divider()
                Button("Open Camera Settings...") { gazeStore.openCameraPrivacySettings() }
            }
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
                    .foregroundStyle(P.ink3)
            }

            if let source = cap.activeSourceLabel, !source.isEmpty {
                Text("Source: \(source)")
                    .font(.system(size: 11))
                    .foregroundStyle(P.ink3)
            }

            if cap.supportsBindingsInspector {
                Divider()
                Text("Live direct bindings (hardware speed)")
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
                    Text("Visual source (camera-bus.json)")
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

    private func inactiveGlyphColor(_ cap: CapabilityDescriptor) -> Color {
        if let raw = cap.inactiveSymbolTone {
            switch raw {
            case "red": return Color(nsColor: .systemRed)
            case "emerald", "green": return Color(nsColor: .systemGreen)
            case "amber": return P.hold
            case "cobalt", "sky": return P.sky
            default: break
            }
        }
        return cap.telemetryState == .unavailable ? P.ink3.opacity(0.45) : P.ink3
    }

    private func badgeTone(_ raw: String) -> TactileIconBadge.Tone {
        switch raw {
        case "cobalt": return .cobalt
        case "indigo": return .indigo
        case "emerald": return .emerald
        case "teal": return .teal
        case "amber": return .amber
        case "crimson": return .crimson
        case "slate": return .slate
        default: return .graphite
        }
    }

    private func tileHelp(_ cap: CapabilityDescriptor) -> String {
        var parts = ["\(cap.label): \(cap.telemetryState.label)"]
        if let src = cap.activeSourceLabel, !src.isEmpty { parts.append(src) }
        if let reason = cap.telemetryReason, !reason.isEmpty { parts.append(reason) }
        parts.append("Right-click for bindings")
        return parts.joined(separator: " · ")
    }
}
