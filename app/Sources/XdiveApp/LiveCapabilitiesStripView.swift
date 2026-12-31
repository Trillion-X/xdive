import ScreenLookMacChrome
import SharedCameraBus
import SwiftUI
import XdiveClient
import XdiveCore

struct LiveCapabilitiesStripView<Composer: View, People: View, Mixer: View, Controls: View>: View {
    @ObservedObject var state: AppState
    @ObservedObject var hoverPopoverGroup: ScreenLookHoverPopoverGroup
    @Binding var composerOpen: Bool
    @Binding var peopleOpen: Bool
    let hearer: String
    let openSettings: () -> Void
    @ViewBuilder let composer: () -> Composer
    @ViewBuilder let people: () -> People
    @ViewBuilder let mixer: () -> Mixer
    @ViewBuilder let controls: () -> Controls

    @ObservedObject private var gazeStore = MultimodalGazeGesturesStore.shared
    @ObservedObject private var directPlane = DirectPlaneRuntime.shared
    @ObservedObject private var vision = VisionMultimodalTracker.shared
    @ObservedObject private var silentBridge = HeadphoneSilentSpeechBridge.shared
    @ObservedObject private var cameraSilentBridge = CameraSilentSpeechBridge.shared
    @Environment(\.popoverShotStatic) private var shotStatic

    var body: some View {
        HStack(spacing: ScreenLookControlMetrics.gap) {
            ForEach(Sense.allCases) { sense in
                let telemetry = directPlane.capabilities.first { $0.id == sense.id }?.telemetryState ?? .unavailable
                icon(sense.id, sense.symbol, "\(sense.rawValue), \(telemetry.label)",
                     active: telemetry.isOn, interrupted: telemetry == .interrupted) {
                    hoverPopoverGroup.toggleClickPin(id: sense.id)
                } panel: {
                    SenseCard(state: state, sense: sense, hearer: hearer, openSettings: openSettings)
                }
            }
            icon("type", "keyboard", "Write to anyone", active: composerOpen) {
                hoverPopoverGroup.dismissAll()
                withAnimation(Theme.Motion.snappy) { composerOpen.toggle() }
            } panel: { composer() }
            icon("people", "person.2", "People", active: peopleOpen || hoverPopoverGroup.pinnedID == "people") {
                hoverPopoverGroup.toggleClickPin(id: "people")
            } panel: { people() }
            icon("speakers", state.voiceMuted ? "speaker.slash" : "speaker.wave.2.fill", "Speakers",
                 active: !state.voiceMuted && state.voiceVolume > 0.001) {
                let isSilent = state.voiceMuted || state.voiceVolume <= 0.001
                if isSilent && state.voiceVolume <= 0.001 { state.voiceVolume = 1 }
                state.voiceMuted = !isSilent
            } panel: { mixer() }
            icon("controls", "slider.horizontal.3", "Controls and settings", active: hoverPopoverGroup.pinnedID == "controls") {
                hoverPopoverGroup.toggleClickPin(id: "controls")
            } panel: { controls() }
        }
        .onAppear {
            guard !shotStatic, hoverPopoverGroup.ordersPanelFront else { return }
            Task { await gazeStore.refreshCameras() }
            syncAll()
        }
        .onChange(of: gazeStore.handGesturesEnabled) { _, _ in syncAll() }
        .onChange(of: gazeStore.gazeState.gazeEnabled) { _, _ in syncAll() }
        .onChange(of: vision.status) { _, _ in syncAll() }
        .onChange(of: state.live) { _, _ in directPlane.refreshCapabilities() }
        .onChange(of: state.isMicMuted) { _, _ in directPlane.refreshCapabilities() }
        .onChange(of: silentBridge.isListening) { _, _ in directPlane.refreshCapabilities() }
        .onChange(of: cameraSilentBridge.telemetryState) { _, _ in directPlane.refreshCapabilities() }
    }

    private func icon<Panel: View>(
        _ id: String, _ symbol: String, _ label: String, active: Bool, interrupted: Bool = false,
        action: @escaping () -> Void, @ViewBuilder panel: @escaping () -> Panel
    ) -> some View {
        ScreenLookTactileButton(
            symbol: symbol, variant: .subtle, isActive: active,
            tint: interrupted ? Color(nsColor: .systemRed) : active ? Color(nsColor: .systemGreen) : P.ink3,
            accessibilityLabelText: label, action: action
        )
        .screenLookHoverPopover(id: id, group: hoverPopoverGroup, arrowEdge: .top,
                               enabled: !shotStatic, handlesTap: false, content: panel)
    }

    private func syncAll() {
        directPlane.syncPerceptionFlags(
            handsEnabled: gazeStore.handGesturesEnabled,
            faceEyesEnabled: gazeStore.gazeState.gazeEnabled,
            trackerStatus: vision.status,
            sourceLabel: gazeStore.selectedCameraName
        )
    }

    enum Sense: String, CaseIterable, Identifiable {
        case hands = "Hands"
        case eyes = "Eyes & face"
        case voice = "Voice"
        case silent = "Silent shortcuts"

        var id: String {
            switch self {
            case .hands: return "cap:camera_hands:main"
            case .eyes: return "cap:camera_face_eyes:main"
            case .voice: return "cap:mic_voice:main"
            case .silent: return "cap:silent_speech:main"
            }
        }

        @MainActor
        func toggle(using directPlane: DirectPlaneRuntime, camera: MultimodalGazeGesturesStore) {
            if self == .hands, camera.handGesturesEnabled {
                camera.setHandGesturesEnabled(false)
            } else if self == .eyes, camera.gazeState.gazeEnabled {
                camera.setGazeEnabled(false)
            } else {
                directPlane.toggleCapability(id: id)
            }
        }

        @MainActor
        func isEnabled(_ capability: CapabilityDescriptor?, camera: MultimodalGazeGesturesStore) -> Bool {
            switch self {
            case .hands: return camera.handGesturesEnabled
            case .eyes: return camera.gazeState.gazeEnabled
            default: return capability?.telemetryState.isOn == true
            }
        }

        var symbol: String {
            switch self {
            case .hands: return "hand.raised"
            case .eyes: return "faceid"
            case .voice: return "waveform"
            case .silent: return "mouth"
            }
        }
    }

    private struct SenseCard: View {
        @ObservedObject var state: AppState
        let sense: Sense
        let hearer: String
        let openSettings: () -> Void
        @ObservedObject private var gazeStore = MultimodalGazeGesturesStore.shared
        @ObservedObject private var directPlane = DirectPlaneRuntime.shared

        private var capability: CapabilityDescriptor? {
            directPlane.capabilities.first { $0.id == sense.id }
        }

        var body: some View {
            let telemetry = capability?.telemetryState ?? .unavailable
            MenuCard(sense.rawValue) {
                MenuCardLines(high: 420) {
                    ScreenLookMenuRow(label: sense.isEnabled(capability, camera: gazeStore) ? "Turn off" : "Turn on",
                                      symbol: sense.symbol, trailingText: status(telemetry)) {
                        sense.toggle(using: directPlane, camera: gazeStore)
                    }
                    if let reason = capability?.telemetryReason {
                        note(reason)
                    }
                    switch sense {
                    case .hands, .eyes:
                        cameraControls
                        if sense == .hands {
                            SensingMenuRow()
                            note(directPlane.keepMouseEnforced ? "Keep mouse is on" : "Keep mouse is off")
                        } else {
                            ScreenLookMenuRow(label: "Calibrate gaze", symbol: "scope") {
                                openSettings()
                                gazeStore.startQuickCalibration()
                            }
                        }
                    case .voice:
                        voiceControls
                    case .silent:
                        note(capability?.activeSourceLabel ?? "Headphones / Camera")
                        MotionReadiness(openSettings: openSettings)
                    }
                }
            }
        }

        private func status(_ telemetry: CapabilityTelemetryState) -> String {
            guard sense == .voice else { return telemetry.label }
            if state.isMicOff { return "Mic off" }
            return state.isHeard ? "Listening" : telemetry.label
        }

        private func note(_ text: String) -> some View {
            Text(text)
                .font(Theme.Typography.callout)
                .foregroundStyle(P.ink2)
                .padding(.horizontal, Theme.Space.s12)
                .padding(.vertical, Theme.Space.s4)
        }

        @ViewBuilder private var cameraControls: some View {
            if directPlane.interruptReason != nil {
                ScreenLookMenuRow(label: "Allow Camera", symbol: "video.badge.exclamationmark") {
                    gazeStore.openCameraPrivacySettings()
                }
            }
            ForEach(gazeStore.discoveredCameras.filter { !$0.excluded }, id: \.device.uniqueID) { entry in
                ScreenLookMenuRow(label: entry.device.localizedName, symbol: "video",
                                  trailingSymbol: gazeStore.cameraConfig.preferredDeviceUID == entry.device.uniqueID ? "checkmark" : nil) {
                    gazeStore.selectCamera(uid: entry.device.uniqueID)
                }
            }
            ForEach(directPlane.bindings) { binding in
                ScreenLookMenuRow(label: binding.label, symbol: "link", trailingSymbol: binding.enabled ? "checkmark" : nil) {
                    directPlane.toggleBinding(id: binding.id)
                }
                .accessibilityValue(binding.enabled ? "On" : "Off")
            }
        }

        @ViewBuilder private var voiceControls: some View {
            ScreenLookMenuRow(label: "Live Duplex", symbol: "waveform",
                              trailingSymbol: state.voiceCaptureMode == .liveDuplex ? "checkmark" : nil) { state.setLive(true) }
            ScreenLookMenuRow(label: "Always Listening", symbol: "ear",
                              trailingSymbol: !state.live && state.handsFree ? "checkmark" : nil) {
                if state.live { state.setLive(false) }
                if !state.isMicMuted && state.listeningOff { state.setMicMuted(false) }
                state.setHandsFree(true)
            }
            ScreenLookMenuRow(label: "Hold-to-Talk", symbol: "keyboard",
                              trailingSymbol: !state.live && !state.handsFree ? "checkmark" : nil) {
                if state.live { state.setLive(false) }
                state.setHandsFree(false)
                if !state.isMicMuted && state.listeningOff { state.setMicMuted(false) }
            }
            ScreenLookMenuRow(label: state.isMicOff ? "Unmute mic" : "Mute mic",
                              symbol: state.isMicOff ? "mic" : "mic.slash") { state.toggleMicMute() }
            if state.isHeard || state.isHeardInRoom { note(hearer) }
        }
    }
}

struct SensingMenuRow: View {
    @ObservedObject private var directPlane = DirectPlaneRuntime.shared
    @ObservedObject private var camera = MultimodalGazeGesturesStore.shared

    var body: some View {
        let isOn = camera.handGesturesEnabled || camera.gazeState.gazeEnabled || directPlane.anyToggleableExpressionOn
        ScreenLookMenuRow(label: isOn ? "Disable hands, eyes & voice" : "Enable hands, eyes & voice", symbol: "sensor") {
            if isOn {
                if camera.handGesturesEnabled { camera.setHandGesturesEnabled(false) }
                if camera.gazeState.gazeEnabled { camera.setGazeEnabled(false) }
            }
            directPlane.setAllExpressionCapabilitiesEnabled(!isOn)
        }
    }
}

struct MotionReadiness: View {
    @ObservedObject private var motion = HeadphoneSilentSpeechBridge.shared
    let openSettings: () -> Void

    var body: some View {
        ScreenLookTactileButton(title: "AirPods · \(motion.shortcutStatus)", variant: .subtle, action: openSettings)
    }
}
