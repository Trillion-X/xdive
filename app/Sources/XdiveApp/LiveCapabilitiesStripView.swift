import AVFoundation
import ScreenLookMacChrome
import SharedCameraBus
import SwiftUI
import XdiveClient
import XdiveCore

/// Dynamic Open-DATA Live Capabilities Strip (`capabilities.v1`) for the Mac menu-bar surface.
///
/// Follows PLAN.md Rules 6A-6E:
/// - Zero closed 7-sense enum: renders dynamically from live Expression + Perception descriptors.
/// - Plain bulk toggle: "Turn all on" / "Turn all off" (never "Flow (all on)").
/// - 7 honest live telemetry states on `TactileIconBadge` (5-layer 3D beveled squircle):
///   strictly ZERO fake decorative motion when `.enabled` and idle; micro-motion ONLY in `.tracking`, `.recognizing`, or `.acting`.
/// - Equal first-class visibility for Freedom of Perception (connected displays/projectors & audio outputs)
///   alongside Freedom of Expression (Hands, Eyes & Face, Voice, Silent speech, Sound).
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

    /// Dynamically assembled open-DATA descriptors covering both Expression and Perception.
    private var capabilities: [CapabilityDescriptor] {
        var list: [CapabilityDescriptor] = []

        // 1. Hands (continuous 60 Hz finger-pointer + pinch-click/drag + discrete gestures via ANY visual source)
        let handState: CapabilityTelemetryState = {
            if !gazeStore.handGesturesEnabled { return .available }
            return directPlane.handTelemetry
        }()
        list.append(CapabilityDescriptor(
            id: "cap:camera_hands:main",
            freedom: "expression",
            kind: "camera_hands",
            label: "Hands",
            symbol: "hand.raised.fill",
            tone: "cobalt",
            signalsOut: ["point", "path", "pinch", "gesture"],
            telemetryState: handState,
            telemetryReason: handState == .interrupted || handState == .unavailable ? directPlane.interruptReason : nil,
            latencyClass: "hardware_direct",
            activeSourceLabel: gazeStore.selectedCameraName,
            liveOffsetX: directPlane.handOffset.x,
            liveOffsetY: directPlane.handOffset.y
        ))

        // 2. Eyes & Face (gaze, blinks, winks, head pose via ANY visual source)
        let faceState: CapabilityTelemetryState = {
            if !gazeStore.gazeState.gazeEnabled { return .available }
            return directPlane.faceEyesTelemetry
        }()
        list.append(CapabilityDescriptor(
            id: "cap:camera_face_eyes:main",
            freedom: "expression",
            kind: "camera_face_eyes",
            label: "Eyes & face",
            symbol: "faceid",
            tone: "indigo",
            signalsOut: ["gaze", "blink", "expression", "head_pose"],
            telemetryState: faceState,
            telemetryReason: faceState == .interrupted || faceState == .unavailable ? directPlane.interruptReason : nil,
            latencyClass: "hardware_direct",
            activeSourceLabel: gazeStore.selectedCameraName,
            liveOffsetX: directPlane.headOffset.x,
            liveOffsetY: directPlane.headOffset.y
        ))

        // 3. Voice (live listening & mic telemetry)
        let voiceState: CapabilityTelemetryState = {
            if state.isMicMuted { return .available }
            if state.live { return state.liveVoice ? .tracking : .enabled }
            return .available
        }()
        list.append(CapabilityDescriptor(
            id: "cap:mic_voice:main",
            freedom: "expression",
            kind: "mic_voice",
            label: "Voice",
            symbol: "waveform",
            tone: "emerald",
            signalsOut: ["utterance"],
            telemetryState: voiceState,
            latencyClass: "fast_intelligence",
            liveLevel: state.liveVoice ? 1.0 : 0.0
        ))

        // 4. Silent speech (interchangeable Headphones + BYO Camera lip-reading providers on SharedCameraBus)
        let silentState: CapabilityTelemetryState = {
            if cameraSilentBridge.telemetryState.isOn { return cameraSilentBridge.telemetryState }
            if silentBridge.isListening { return .tracking }
            return .available
        }()
        let silentSource: String = {
            switch (silentBridge.isListening, cameraSilentBridge.telemetryState.isOn) {
            case (true, true): return "Headphones + Camera"
            case (true, false): return "Headphones"
            case (false, true): return "Camera (\(gazeStore.selectedCameraName))"
            case (false, false): return "Headphones / Camera"
            }
        }()
        list.append(CapabilityDescriptor(
            id: "cap:silent_speech:main",
            freedom: "expression",
            kind: "silent_speech",
            label: "Silent",
            symbol: "mouth.fill",
            tone: "teal",
            signalsOut: ["utterance"],
            telemetryState: silentState,
            latencyClass: "fast_intelligence",
            activeSourceLabel: silentSource
        ))

        // 5. Freedom of Perception — Live Audio Output (speakers / AirPods / headphones)
        let audioOutName = DirectPlaneRuntime.defaultAudioOutputName()
        let audioSymbol = audioOutName.localizedCaseInsensitiveContains("airpod") ? "airpodspro"
            : (audioOutName.localizedCaseInsensitiveContains("headphone") ? "headphones" : "speaker.wave.2.fill")
        list.append(CapabilityDescriptor(
            id: "cap:audio_output:default",
            freedom: "perception",
            kind: "audio_output",
            label: shortOutputLabel(audioOutName, fallback: "Audio"),
            symbol: audioSymbol,
            tone: "amber",
            signalsIn: ["audio_stream"],
            telemetryState: state.voiceMuted ? .available : .enabled,
            telemetryReason: state.voiceMuted ? "Voice output muted" : nil,
            latencyClass: "hardware_direct",
            activeSourceLabel: audioOutName
        ))

        // 6. Freedom of Perception — Live Displays & Projectors
        let displays = DirectPlaneRuntime.connectedDisplaysSummary()
        list.append(CapabilityDescriptor(
            id: "cap:display_output:all",
            freedom: "perception",
            kind: "display_output",
            label: displays.count > 1 ? "\(displays.count) screens" : "Screen",
            symbol: displays.count > 1 ? "display.2" : "macwindow",
            tone: "slate",
            signalsIn: ["visual_layer", "cursor", "ink"],
            telemetryState: displays.count > 0 ? .enabled : .unavailable,
            latencyClass: "hardware_direct",
            activeSourceLabel: displays.label
        ))

        return list
    }

    private var anyExpressionOn: Bool {
        gazeStore.handGesturesEnabled
            || gazeStore.gazeState.gazeEnabled
            || (state.live && !state.isMicMuted)
            || silentBridge.isListening
            || cameraSilentBridge.telemetryState.isOn
    }

    private var liveStatusText: String? {
        if let reason = directPlane.interruptReason, !reason.isEmpty {
            return reason
        }
        if directPlane.handTelemetry == .acting {
            let ms = max(1, Int(directPlane.lastLatencyMs.rounded()))
            return "Direct control · \(ms) ms · Esc×2 to stop"
        }
        if directPlane.handTelemetry == .tracking || directPlane.faceEyesTelemetry == .tracking {
            let src = gazeStore.selectedCameraName
            return src.isEmpty ? "Tracking live" : "Tracking · \(src)"
        }
        if gazeStore.handGesturesEnabled || gazeStore.gazeState.gazeEnabled {
            return "Camera ready · show hand or look"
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
                    toggleAllSenses()
                } label: {
                    Text(anyExpressionOn ? "Turn all off" : "Turn all on")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(anyExpressionOn ? P.ink : P.canopy)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(
                            Capsule().fill(anyExpressionOn ? P.hairline.opacity(0.65) : P.canopy.opacity(0.14))
                        )
                }
                .buttonStyle(.plain)
            }

            HStack(spacing: 6) {
                ForEach(capabilities) { cap in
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
            syncRuntimeFlags()
        }
        .onChange(of: gazeStore.handGesturesEnabled) { _, _ in syncRuntimeFlags() }
        .onChange(of: gazeStore.gazeState.gazeEnabled) { _, _ in syncRuntimeFlags() }
        .onChange(of: vision.status) { _, _ in syncRuntimeFlags() }
    }

    @ViewBuilder
    private func capabilityTile(_ cap: CapabilityDescriptor) -> some View {
        let isOn = cap.telemetryState.isOn
        let allowsMotion = cap.telemetryState.allowsLiveMotion && !reduceMotion
        let dx: CGFloat = allowsMotion ? CGFloat((cap.liveOffsetX ?? 0) * 2.2) : 0
        let dy: CGFloat = allowsMotion ? CGFloat((cap.liveOffsetY ?? 0) * 2.2) : 0
        let ringColor: Color? = {
            switch cap.telemetryState {
            case .acting: return P.canopy
            case .recognizing: return Color(.sRGB, red: 0.96, green: 0.62, blue: 0.14, opacity: 1)
            case .tracking: return Color(.sRGB, red: 0.25, green: 0.56, blue: 0.98, opacity: 0.75)
            case .interrupted: return P.cutaway
            default: return nil
            }
        }()

        Button {
            handleTileClick(cap)
        } label: {
            VStack(spacing: 4) {
                ZStack {
                    if isOn {
                        TactileIconBadge(symbol: cap.symbol, tone: badgeTone(cap.tone), size: 32, symbolScale: 0.44)
                            .offset(x: dx, y: dy)
                            .animation(allowsMotion ? .easeOut(duration: 0.08) : nil, value: dx)
                            .animation(allowsMotion ? .easeOut(duration: 0.08) : nil, value: dy)
                    } else {
                        RoundedRectangle(cornerRadius: 9, style: .continuous)
                            .fill(colorScheme == .dark ? Color.white.opacity(0.06) : Color.black.opacity(0.05))
                            .overlay(
                                RoundedRectangle(cornerRadius: 9, style: .continuous)
                                    .strokeBorder(P.hairline, lineWidth: 0.75)
                            )
                            .frame(width: 32, height: 32)
                            .overlay {
                                Image(systemName: cap.symbol)
                                    .font(.system(size: 13, weight: .medium))
                                    .foregroundStyle(cap.telemetryState == .unavailable ? P.ink3.opacity(0.45) : P.ink3)
                            }
                    }

                    if let ringColor {
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .strokeBorder(ringColor, lineWidth: 1.5)
                            .frame(width: 36, height: 36)
                    }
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
            Button(isOn ? "Turn off" : "Turn on") { handleTileClick(cap) }
            Button("Bindings & source...") { inspectedCapabilityID = cap.id }
            if cap.kind == "camera_hands" || cap.kind == "camera_face_eyes" {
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

            if cap.kind == "camera_hands" || cap.kind == "camera_face_eyes" {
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

    private func toggleAllSenses() {
        if anyExpressionOn {
            gazeStore.setHandGesturesEnabled(false)
            gazeStore.setGazeEnabled(false)
            silentBridge.stop()
            cameraSilentBridge.stop()
            if state.live { state.setLive(false) }
            syncRuntimeFlags()
        } else {
            enableCameraWithPermission {
                directPlane.setDirectControlEnabled(true)
                gazeStore.setHandGesturesEnabled(true)
                gazeStore.setGazeEnabled(true)
                if cameraSilentBridge.telemetryState != .unavailable {
                    cameraSilentBridge.start()
                }
                syncRuntimeFlags()
            }
        }
    }

    private func handleTileClick(_ cap: CapabilityDescriptor) {
        switch cap.kind {
        case "camera_hands":
            if gazeStore.handGesturesEnabled {
                gazeStore.setHandGesturesEnabled(false)
                syncRuntimeFlags()
            } else {
                enableCameraWithPermission {
                    directPlane.setDirectControlEnabled(true)
                    gazeStore.setHandGesturesEnabled(true)
                    syncRuntimeFlags()
                }
            }
        case "camera_face_eyes":
            if gazeStore.gazeState.gazeEnabled {
                gazeStore.setGazeEnabled(false)
                syncRuntimeFlags()
            } else {
                enableCameraWithPermission {
                    gazeStore.setGazeEnabled(true)
                    syncRuntimeFlags()
                }
            }
        case "mic_voice":
            if state.live && !state.isMicMuted {
                state.setLive(false)
            } else {
                if state.isMicMuted { state.setMicMuted(false) }
                if !state.live { state.setLive(true) }
            }
        case "silent_speech":
            if silentBridge.isListening || cameraSilentBridge.telemetryState.isOn {
                silentBridge.stop()
                cameraSilentBridge.stop()
            } else {
                silentBridge.start()
                if cameraSilentBridge.telemetryState != .unavailable {
                    enableCameraWithPermission {
                        cameraSilentBridge.start()
                    }
                }
            }
        case "audio_output":
            state.voiceMuted.toggle()
        default:
            inspectedCapabilityID = cap.id
        }
    }

    private func enableCameraWithPermission(_ onAuthorized: @escaping @MainActor () -> Void) {
        let auth = AVCaptureDevice.authorizationStatus(for: .video)
        switch auth {
        case .authorized:
            onAuthorized()
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .video) { granted in
                Task { @MainActor in
                    await gazeStore.refreshCameras()
                    if granted {
                        onAuthorized()
                    } else {
                        syncRuntimeFlags()
                    }
                }
            }
        case .denied, .restricted:
            gazeStore.openCameraPrivacySettings()
            syncRuntimeFlags()
        @unknown default:
            onAuthorized()
        }
    }

    private func syncRuntimeFlags() {
        directPlane.syncPerceptionFlags(
            handsEnabled: gazeStore.handGesturesEnabled,
            faceEyesEnabled: gazeStore.gazeState.gazeEnabled,
            trackerStatus: vision.status,
            sourceLabel: gazeStore.selectedCameraName
        )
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

    private func shortOutputLabel(_ name: String, fallback: String) -> String {
        if name.localizedCaseInsensitiveContains("airpod") { return "AirPods" }
        if name.localizedCaseInsensitiveContains("macbook") { return "Speakers" }
        if name.localizedCaseInsensitiveContains("headphone") { return "Headphones" }
        let first = name.split(separator: " ").first.map(String.init) ?? fallback
        return first.count <= 10 ? first : String(first.prefix(9))
    }

    private func tileHelp(_ cap: CapabilityDescriptor) -> String {
        var parts = ["\(cap.label): \(cap.telemetryState.label)"]
        if let src = cap.activeSourceLabel, !src.isEmpty { parts.append(src) }
        if let reason = cap.telemetryReason, !reason.isEmpty { parts.append(reason) }
        parts.append("Right-click for bindings")
        return parts.joined(separator: " · ")
    }
}
