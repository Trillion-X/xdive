import AppKit
import ScreenLookMacChrome
import CoreVideo
import Foundation
import SharedCameraBus
import SwiftUI
import Testing
import XdiveClient
import XdiveCore
@testable import XdiveApp

private final class MockFaceCameraBackend: CameraCaptureBackend {
    var devices: [CameraDeviceDescriptor]
    private(set) var isRunning: Bool = false
    private(set) var activeDeviceUID: String?
    private(set) var currentFPS: Double = 30.0
    var activeSessionCount: Int { isRunning ? 1 : 0 }
    var stopCount: Int = 0
    private var frameHandler: (@Sendable (CVPixelBuffer, Double) -> Void)?

    init(devices: [CameraDeviceDescriptor]) {
        self.devices = devices
    }

    func availableDevices() -> [CameraDeviceDescriptor] { devices }

    func start(
        device: CameraDeviceDescriptor,
        config: CameraBusConfig,
        onFrame: @escaping @Sendable (CVPixelBuffer, Double) -> Void
    ) throws {
        isRunning = true
        activeDeviceUID = device.uniqueID
        currentFPS = config.fpsActive
        frameHandler = onFrame
    }

    func setTargetFPS(_ fps: Double) { currentFPS = fps }

    func stopAndRelease() {
        isRunning = false
        activeDeviceUID = nil
        frameHandler = nil
        stopCount += 1
    }
}

private final class FakeEnrollmentMic: MicrophoneStreaming {
    var onChunk: ((Data) -> Void)?
    var onLevel: ((Double) -> Void)?
    var deviceID: UInt32?
    var started = false
    var stopped = false

    func start() throws { started = true }
    func stop() { stopped = true }
}

private final class TestBox<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: Value
    init(_ value: Value) { self.storage = value }
    var value: Value {
        get { lock.lock(); defer { lock.unlock() }; return storage }
        set { lock.lock(); defer { lock.unlock() }; storage = newValue }
    }
}

private final class RecordedOps: @unchecked Sendable {
    private let lock = NSLock()
    var ops: [[String: Any]] = []

    func append(_ payload: [String: Any]) {
        lock.lock()
        ops.append(payload)
        lock.unlock()
    }
}

@MainActor
private func makeTestAppState() -> AppState {
    let suite = "ai.xdive.app.profile-tests.\(UUID().uuidString)"
    let store = UserDefaults(suiteName: suite)!
    store.removePersistentDomain(forName: suite)
    let state = AppState(store: store)
    state.keyIsSaved = { _ in true }
    return state
}

private func sampleProfilesReply(activeID: String = "human:alex-mercer", samplesCount: Int = 45, gateEnabled: Bool = true) -> [String: Any] {
    [
        "ok": true,
        "active_profile_id": activeID,
        "voice_gate_enabled": gateEnabled,
        "voice_samples_count": samplesCount,
        "profiles": [
            [
                "id": "human:alex-mercer",
                "name": "Alex Mercer",
                "actor_kind": "human",
                "active": activeID == "human:alex-mercer",
                "voice_samples_count": samplesCount,
                "face_samples_count": 93,
                "setups": [
                    "voice_signature": ["completed": samplesCount > 0, "summary": samplesCount > 0 ? "Ready" : "Not set up", "samples_count": samplesCount],
                    "face_recognition": ["completed": true, "summary": "Ready", "samples_count": 93],
                    "silent_speech": ["completed": false, "summary": "Not set up"],
                    "custom_gestures": ["completed": true, "summary": "Ready", "count": 5],
                ],
                "gestures": [
                    ["id": "pinch-confirm", "label": "Pinch to confirm", "action": "approve_active_suggestion", "trigger_modality": "hand_gesture", "enabled": true, "custom": false],
                ],
            ],
            [
                "id": "human:studio-guest",
                "name": "Studio Guest",
                "actor_kind": "human",
                "active": activeID == "human:studio-guest",
                "voice_samples_count": 0,
                "face_samples_count": 0,
                "setups": [
                    "voice_signature": ["completed": false, "summary": "Not set up", "samples_count": 0],
                    "face_recognition": ["completed": false, "summary": "Not set up", "samples_count": 0],
                    "silent_speech": ["completed": false, "summary": "Not set up"],
                    "custom_gestures": ["completed": true, "summary": "Ready", "count": 5],
                ],
                "gestures": [],
            ],
        ],
    ]
}

@Suite struct ProfileSetupTests {
    @MainActor
    @Test func profileSetupViewRendersInDarkAndLightModes() {
        _ = NSApplication.shared
        let state = makeTestAppState()
        let controller = ProfileSetupController.previewSample()

        // Render both static screenshot mode AND live interactive mode (verifying Switch button
        // renders cleanly without any Menu/NSPopUpButton yellow-box fallback in both 1-profile and 2-profile states).
        for profileCount in [2, 1] {
            let scoped = ProfileSetupController.previewSample()
            if profileCount == 1 {
                scoped.profiles = Array(scoped.profiles.prefix(1))
            }
            for isStatic in [true, false] {
                for scheme in [ColorScheme.dark, ColorScheme.light] {
                    let view = ProfileSetupView(state: state, controller: scoped)
                        .frame(width: 560)
                        .environment(\.profileShotStatic, isStatic)
                        .environment(\.colorScheme, scheme)
                    let renderer = ImageRenderer(content: view)
                    renderer.scale = 1
                    let image = renderer.cgImage
                    #expect(image != nil, "ProfileSetupView failed to render (profiles=\(profileCount), static=\(isStatic), \(scheme))")
                    #expect((image?.width ?? 0) >= 500)
                    #expect((image?.height ?? 0) >= 280)
                }
            }
        }
        #expect(controller.activeProfile?.activeStatusLine == "Active profile · 3 of 4 ready")
        #expect(SettingsView.Pane.allCases.contains(.profiles))
    }

    @MainActor
    @Test func canopySwitchMatchesConcentricRoundedSquareGeometry() {
        _ = NSApplication.shared
        #expect(CanopySwitch.trackWidth == 44)
        #expect(CanopySwitch.trackHeight == 22)
        #expect(CanopySwitch.trackCornerRadius == 7)
        #expect(CanopySwitch.thumbWidth == 22)
        #expect(CanopySwitch.thumbHeight == 18)
        #expect(CanopySwitch.thumbCornerRadius == 5)
        #expect(CanopySwitch.trackInset == 2)
        #expect(CanopySwitch.trackCornerRadius - CanopySwitch.thumbCornerRadius == CanopySwitch.trackInset)
        #expect(CanopySwitch.trackHeight - CanopySwitch.thumbHeight == CanopySwitch.trackInset * 2)
        #expect(CanopySwitch.thumbTravel == 18)
        #expect(CanopySwitch.gradientScale == 2.8)
        #expect(CanopySwitch.offBorderWidth == 0.5)
        #expect(CanopySwitch.onDuration == 0.25)
        #expect(CanopySwitch.offDuration == 0.125)
        #expect(CanopySwitch.motion(isOn: true, reduceMotion: true) == nil)
        #expect(CanopySwitch.motion(isOn: true, reduceMotion: false) != nil)

        for scheme in [ColorScheme.dark, ColorScheme.light] {
            for isOn in [false, true] {
                let renderer = ImageRenderer(
                    content: CanopySwitchTrack(isOn: isOn)
                        .padding(4)
                        .environment(\.colorScheme, scheme)
                )
                renderer.scale = 2
                let image = renderer.cgImage
                #expect(image != nil, "CanopySwitchTrack failed to render (isOn=\(isOn), \(scheme))")
                #expect((image?.width ?? 0) >= 88)
            }
        }
    }

    @MainActor
    @Test func personalSignatureOrbIsDeterministicAcrossAllFourPillars() {
        _ = NSApplication.shared
        let base = ProfileSetupController.previewSample().activeProfile!

        // Deterministic across repeated evaluations (zero randomness)
        let g1 = PersonalSignatureGeometry.compute(for: base)
        let g2 = PersonalSignatureGeometry.compute(for: base)
        #expect(g1 == g2)
        #expect(g1.voiceReady == true)
        #expect(g1.faceReady == true)
        #expect(g1.silentSpeechReady == false)
        #expect(g1.customGesturesReady == true)
        #expect(g1.readyCount == 3)
        #expect(g1.voiceContour.count == 64)
        #expect(!g1.spectrumTones.isEmpty)

        // Pillar 1: Voice bands shape the smooth radial Nuraphone contour wave
        var voiceChanged = base
        voiceChanged.voiceBands = [0.95, 0.15, 0.90, 0.20, 0.85, 0.10, 0.80, 0.25, 0.70, 0.15, 0.60, 0.10]
        #expect(PersonalSignatureGeometry.compute(for: voiceChanged).voiceContour != g1.voiceContour)

        // Pillar 2: Face vector tunes the aurora spectrum & phase balance
        var faceChanged = base
        faceChanged.faceVector = [0.25, 0.30, 0.28, 0.32, 0.25, 0.30, 0.28, 0.32, 0.25, 0.30, 0.28, 0.32]
        let gFace = PersonalSignatureGeometry.compute(for: faceChanged)
        #expect(gFace.spectrumTones != g1.spectrumTones || gFace.harmonicPhase != g1.harmonicPhase)

        // Pillar 3: Silent speech setup tunes harmonic phase & adds emerald aurora tone
        var silentChanged = base
        silentChanged.silentSpeech = .ready
        silentChanged.silentSpeechCues = ["yes", "stop", "next"]
        let gSilent = PersonalSignatureGeometry.compute(for: silentChanged)
        #expect(gSilent.silentSpeechReady == true)
        #expect(gSilent.harmonicPhase != g1.harmonicPhase)
        #expect(gSilent.spectrumTones.contains(.landed))

        // Pillar 4: Changing active gestures modulates aurora luminous depth & glow strength
        var gestureChanged = base
        gestureChanged.gestures[0].enabled = false
        let gGest = PersonalSignatureGeometry.compute(for: gestureChanged)
        #expect(gGest.glowStrength < g1.glowStrength)

        // Visual render sanity in both color schemes
        for scheme in [ColorScheme.dark, ColorScheme.light] {
            let renderer = ImageRenderer(
                content: PersonalSignatureOrb(profile: silentChanged, size: 64)
                    .padding(6)
                    .environment(\.profileShotStatic, true)
                    .environment(\.colorScheme, scheme)
            )
            renderer.scale = 2
            let image = renderer.cgImage
            #expect(image != nil, "PersonalSignatureOrb failed to render in \(scheme)")
            #expect((image?.width ?? 0) >= 128)
        }
    }

    @MainActor
    @Test func unifiedActionCardAndRowRenderCleanly() {
        _ = NSApplication.shared
        for scheme in [ColorScheme.dark, ColorScheme.light] {
            let view = UnifiedActionCard(spacing: 4) {
                UnifiedActionRow(
                    symbol: "waveform",
                    title: "Voice",
                    status: "Ready",
                    statusActive: true,
                    actionTitle: "Update"
                ) {}
                UnifiedActionRow(
                    symbol: "faceid",
                    title: "Face",
                    status: "Not set up",
                    statusActive: false,
                    actionTitle: "Add face"
                ) {}
            }
            .frame(width: 480)
            .environment(\.colorScheme, scheme)
            let renderer = ImageRenderer(content: view)
            renderer.scale = 2
            #expect(renderer.cgImage != nil, "UnifiedActionCard failed to render in \(scheme)")
        }
    }

    @MainActor
    @Test func profileStatusesUsePlainHumanWordsNeverSampleCounts() {
        let ctrl = ProfileSetupController.previewSample()
        for profile in ctrl.profiles {
            for kind in ProfileSetupKind.allCases {
                let status = profile.status(for: kind)
                #expect(status.displayLabel == "Ready" || status.displayLabel == "Not set up")
                #expect(!status.summary.localizedCaseInsensitiveContains("sample"))
                #expect(!status.summary.localizedCaseInsensitiveContains("mic"))
            }
        }
        #expect(ProfileSetupKind.allCases.map(\.title) == ["Voice", "Face", "Silent speech", "Custom gestures"])
        #expect(!ProfileSetupController.enrollmentPromptSentence.localizedCaseInsensitiveContains("this mic"))

        // Even if an older backend sends raw sample counts in summary, parse sanitizes to Ready / Not set up
        let legacyReply: [String: Any] = [
            "ok": true,
            "active_profile_id": "human:legacy",
            "profiles": [
                [
                    "id": "human:legacy",
                    "name": "Legacy",
                    "active": true,
                    "voice_samples_count": 45,
                    "face_samples_count": 93,
                    "setups": [
                        "voice_signature": ["completed": true, "summary": "45 mic samples", "samples_count": 45],
                        "face_recognition": ["completed": true, "summary": "93 face samples", "samples_count": 93],
                    ],
                ],
            ],
        ]
        ctrl.applyProfilesListReply(legacyReply)
        #expect(ctrl.activeProfile?.voiceSignature.summary == "Ready")
        #expect(ctrl.activeProfile?.faceRecognition.summary == "Ready")
    }

    @MainActor
    @Test func profileSwitchingCreationAndRenameTransitions() async {
        let state = makeTestAppState()
        let recorded = RecordedOps()
        let currentActive = TestBox("human:alex-mercer")

        let controller = ProfileSetupController(
            appState: state,
            transport: { payload in
                recorded.append(payload)
                let op = payload["op"] as? String ?? ""
                switch op {
                case "profiles_list":
                    return sampleProfilesReply(activeID: currentActive.value)
                case "profile_select":
                    currentActive.value = payload["actor_id"] as? String ?? currentActive.value
                    return ["ok": true, "active_profile_id": currentActive.value]
                case "profile_create":
                    let name = payload["name"] as? String ?? "New"
                    currentActive.value = "human:\(name.lowercased())"
                    return ["ok": true, "id": currentActive.value, "name": name, "active_profile_id": currentActive.value]
                case "profile_rename":
                    return ["ok": true, "name": payload["name"] as? String ?? ""]
                default:
                    return ["ok": true]
                }
            }
        )

        await controller.refresh()
        #expect(controller.profiles.count == 2)
        #expect(controller.activeProfile?.name == "Alex Mercer")
        #expect(controller.activeProfile?.voiceSamplesCount == 45)
        #expect(controller.voiceGateEnabled == true)

        await controller.selectProfile("human:studio-guest")
        #expect(controller.activeProfileID == "human:studio-guest")
        #expect(controller.activeProfile?.name == "Studio Guest")
        #expect(state.activeProfileName == "Studio Guest")

        await controller.renameProfile("human:studio-guest", to: "Sam Studio")
        #expect(controller.activeProfile?.name == "Sam Studio")

        await controller.createProfile(name: "Nadia")
        #expect(recorded.ops.contains { ($0["op"] as? String) == "profile_create" && ($0["name"] as? String) == "Nadia" })
    }

    @MainActor
    @Test func voiceEnrollmentStateTransitionsAndWavPayload() async {
        let state = makeTestAppState()
        let fakeMic = FakeEnrollmentMic()
        let recorded = RecordedOps()

        let controller = ProfileSetupController(
            appState: state,
            transport: { payload in
                recorded.append(payload)
                let op = payload["op"] as? String ?? ""
                if op == "profiles_list" {
                    return sampleProfilesReply(samplesCount: 46)
                }
                if op == "profile_voice_enroll" {
                    return ["ok": true, "samples_count": 46, "match_score": 0.91]
                }
                return ["ok": true]
            },
            makeMic: { fakeMic }
        )
        controller.applyProfilesListReply(sampleProfilesReply(samplesCount: 45))

        #expect(controller.enrollmentPhase == .idle)

        // Start recording -> mic opens, phase enters .recording
        controller.startVoiceEnrollment()
        #expect(fakeMic.started == true)
        #expect(controller.enrollmentPhase.isRecording == true)

        // Feed 1.4 seconds of synthetic 24 kHz mono PCM16 sine wave
        let sampleCount = Int(1.4 * Double(VoiceSignatureAudio.sampleRate))
        var samples = [Int16](repeating: 0, count: sampleCount)
        for i in 0..<sampleCount {
            let t = Double(i) / Double(VoiceSignatureAudio.sampleRate)
            samples[i] = Int16(sin(2.0 * Double.pi * 240.0 * t) * 12000.0)
        }
        let pcm = PCMChunker.littleEndian(samples)
        controller.ingestEnrollmentPCMForTesting(pcm, level: 0.72)

        #expect(controller.enrollmentProgress > 0.4)
        #expect(controller.enrollmentBands.count == 12)

        // Finish enrollment -> calls profile_voice_enroll with valid WAV header + consent, transitions to .enrolled
        await controller.finishVoiceEnrollment()
        #expect(fakeMic.stopped == true)
        #expect(controller.enrollmentPhase == .enrolled(samplesCount: 46, matchScore: 0.91))

        let enrollOp = recorded.ops.first { ($0["op"] as? String) == "profile_voice_enroll" }
        #expect(enrollOp != nil)
        let wavB64 = enrollOp?["wav_b64"] as? String ?? ""
        let wavData = Data(base64Encoded: wavB64) ?? Data()
        #expect(wavData.count > 44)
        #expect(String(data: wavData.prefix(4), encoding: .ascii) == "RIFF")
        #expect(String(data: wavData.subdata(in: 8..<12), encoding: .ascii) == "WAVE")
        // The service takes only a plain yes; words were refused.
        #expect((enrollOp?["consent"] as? Bool) == true)

        // Short audio rejection
        controller.startVoiceEnrollment()
        controller.ingestEnrollmentPCMForTesting(Data(repeating: 0, count: 4000), level: 0.3)
        await controller.finishVoiceEnrollment()
        if case .failed(let msg) = controller.enrollmentPhase {
            #expect(msg.contains("1 second"))
        } else {
            Issue.record("Expected short recording to fail cleanly")
        }

        // Cancel returns to .idle
        controller.cancelVoiceEnrollment()
        #expect(controller.enrollmentPhase == .idle)
    }

    @MainActor
    @Test func speakerLockToggleUpdatesStateAndRollsBackOnError() async {
        let state = makeTestAppState()
        let recorded = RecordedOps()
        let failNext = TestBox(false)

        let controller = ProfileSetupController(
            appState: state,
            transport: { payload in
                recorded.append(payload)
                if failNext.value {
                    throw BrainControlSocketError.serverError("brain offline")
                }
                return ["ok": true, "enabled": payload["enabled"] as? Bool ?? true]
            }
        )

        #expect(controller.voiceGateEnabled == true)
        #expect(state.voiceGateEnabled == true)

        await controller.setVoiceGateEnabled(false)
        #expect(controller.voiceGateEnabled == false)
        #expect(state.voiceGateEnabled == false)
        #expect(recorded.ops.last?["op"] as? String == "voice_gate_set")
        #expect(recorded.ops.last?["enabled"] as? Bool == false)

        // Error rolls back cleanly
        failNext.value = true
        await controller.setVoiceGateEnabled(true)
        #expect(controller.voiceGateEnabled == false)
        #expect(state.voiceGateEnabled == false)
        #expect(controller.errorMessage != nil)
    }

    @MainActor
    @Test func onboardingPersonalizeStepIncludesAllFourEqualPillars() async {
        let state = onboardingState()
        // Step 4 no longer holds the lonely "Set up voice" row
        let voiceEntries = await spoken(.voice, state)
        #expect(!voiceEntries.contains { $0.control && $0.label == "Set up voice" })

        // Step 5 holds all four equal-weight personalization pillars + First/Last name capture
        let entries = await spoken(.personalize, state)
        #expect(entries.contains { $0.control && $0.label == "First name" })
        #expect(entries.contains { $0.control && $0.label == "Last name" })
        for kind in ProfileSetupKind.allCases {
            let row = entries.first { $0.control && $0.label.hasPrefix("\(kind.title):") }
            #expect(row != nil, "Onboarding Step 5 must expose \(kind.title)")
        }
        let voiceRow = entries.first { $0.control && $0.label.hasPrefix("Voice:") }
        let voiceHint = voiceRow?.hint ?? ""
        #expect(voiceHint.localizedCaseInsensitiveContains("any mic"))
    }

    @MainActor
    @Test func personalizeNameCaptureParsesSkipsPlaceholdersAndSavesAutomatically() async {
        // Parsing splits First and Last cleanly while treating generic placeholders as empty
        #expect(PersonalizeNameParts.parse(from: "Maya Lin") == PersonalizeNameParts(firstName: "Maya", lastName: "Lin"))
        #expect(PersonalizeNameParts.parse(from: "Maya") == PersonalizeNameParts(firstName: "Maya", lastName: ""))
        #expect(PersonalizeNameParts.parse(from: "Maya R. Lin") == PersonalizeNameParts(firstName: "Maya", lastName: "R. Lin"))
        #expect(PersonalizeNameParts.parse(from: "Primary Profile").isEmpty)
        #expect(PersonalizeNameParts.parse(from: "Your profile").isEmpty)
        #expect(PersonalizeNameParts.parse(from: "   ").isEmpty)
        #expect(PersonalizeNameParts(firstName: "  Nadia ", lastName: " Patel ").combinedName == "Nadia Patel")

        // Saving updates AppState and renames the active profile automatically
        let state = makeTestAppState()
        let recorded = RecordedOps()
        let controller = ProfileSetupController(
            appState: state,
            transport: { payload in
                recorded.append(payload)
                let op = payload["op"] as? String ?? ""
                if op == "profile_rename" {
                    return ["ok": true, "name": payload["name"] as? String ?? ""]
                }
                if op == "profile_create" {
                    return ["ok": true, "id": "human:new", "name": payload["name"] as? String ?? ""]
                }
                return sampleProfilesReply()
            }
        )
        controller.applyProfilesListReply(sampleProfilesReply())

        await OnboardingView.persistPersonalizeName(
            firstName: "Maya",
            lastName: "Lin",
            state: state,
            profileSetup: controller
        )
        #expect(state.activeProfileName == "Maya Lin")
        #expect(controller.activeProfile?.name == "Maya Lin")
        #expect(recorded.ops.contains {
            ($0["op"] as? String) == "profile_rename" && ($0["name"] as? String) == "Maya Lin"
        })
    }

    @MainActor
    @Test func personalizeMotionGraphicsRenderInPendingAndEmeraldCompletedStates() {
        _ = NSApplication.shared
        #expect(ProfileSetupKind.personalizeButtonTitle(completed: false) == "Set up")
        #expect(ProfileSetupKind.personalizeButtonTitle(completed: true) == "Update")

        // Every pillar resolves to a verified real Apple-native SF Symbol on macOS (zero missing blank glyphs)
        for kind in ProfileSetupKind.allCases {
            let symbolName = kind.personalizeMediaSpec.resolvedSymbolName()
            #expect(NSImage(systemSymbolName: symbolName, accessibilityDescription: nil) != nil,
                    "Resolved SF Symbol '\(symbolName)' must exist in macOS catalog for \(kind)")
        }

        // All 4 SF Symbol motion graphics render cleanly in static mode across dark/light & pending/completed
        for kind in ProfileSetupKind.allCases {
            for completed in [false, true] {
                for scheme in [ColorScheme.dark, ColorScheme.light] {
                    let view = PersonalizePillarGraphic(kind: kind, completed: completed, size: 92)
                        .environment(\.onboardingStatic, true)
                        .environment(\.colorScheme, scheme)
                    let renderer = ImageRenderer(content: view)
                    renderer.scale = 2
                    let image = renderer.cgImage
                    #expect(image != nil, "PersonalizePillarGraphic failed (\(kind), completed=\(completed), \(scheme))")
                    #expect((image?.width ?? 0) >= 180)
                    #expect((image?.height ?? 0) >= 180)
                }
            }
        }
    }

    @MainActor
    @Test func faceCalibrationRequiresAllThreeRealPosesAndNeverFakesReady() async {
        // 1. Only excluded streaming/studio cameras available -> MUST fail with clear error, NEVER fake Ready
        let excludedOnlyBackend = MockFaceCameraBackend(devices: [
            CameraDeviceDescriptor(uniqueID: "obs-virt", localizedName: "OBS Virtual Camera", isExternal: true),
            CameraDeviceDescriptor(uniqueID: "sony-cam", localizedName: "Sony A7 IV", modelID: "Cam Link 4K", isExternal: true),
        ])
        let excludedBus = SharedCameraBus(config: .default, backend: excludedOnlyBackend)
        let excludedSession = FaceCalibrationSession(
            busFactory: { excludedBus },
            permissionChecker: { true }
        )
        var excludedCommitCalled = false
        await excludedSession.startCapture(startTimer: false) { _ in
            excludedCommitCalled = true
            return nil
        }
        #expect(excludedSession.phase == FaceCalibrationSession.phaseFailed)
        #expect(excludedSession.errorMessage?.isEmpty == false)
        #expect(excludedCommitCalled == false)
        #expect(excludedOnlyBackend.isRunning == false)
        #expect(!(excludedSession.errorMessage ?? "").localizedCaseInsensitiveContains("OBS"))
        #expect(!(excludedSession.errorMessage ?? "").localizedCaseInsensitiveContains("Sony"))

        // 2. Built-in camera available -> MUST require all 3 guided poses + real frames, never short-circuiting with 0 frames
        let goodBackend = MockFaceCameraBackend(devices: [
            CameraDeviceDescriptor(uniqueID: "obs-virt", localizedName: "OBS Virtual Camera", isExternal: true),
            CameraDeviceDescriptor(uniqueID: "mac-cam", localizedName: "FaceTime HD Camera", isBuiltIn: true),
        ])
        let bus = SharedCameraBus(config: .default, backend: goodBackend)
        let session = FaceCalibrationSession(
            noFrameTimeoutSeconds: 3.0,
            busFactory: { bus },
            permissionChecker: { true }
        )
        var committedPayloads: [[String: Any]] = []
        await session.startCapture(startTimer: false) { payload in
            committedPayloads.append(payload)
            return nil
        }
        #expect(session.phase == FaceCalibrationSession.phaseCapturing)
        #expect(goodBackend.isRunning == true)
        #expect(goodBackend.activeDeviceUID == "mac-cam")
        #expect(session.poses.map(\.id) == ["look_center", "turn_left", "turn_right"])

        // Attempting to commit early with 0 frames MUST fail cleanly (never fakes Ready)
        #expect(session.hasVerifiedAllPoses == false)
        session.advanceTick(dt: 1.6) // elapsed >= 1.5s, but 0 frames delivered -> MUST NOT advance pose 0!
        #expect(session.currentPoseIndex == 0)
        #expect(session.completedPoses.isEmpty)
        #expect(session.poseProgress == 0.0)
        #expect(committedPayloads.isEmpty)

        // Restart fresh and feed real verified frames for each of the 3 poses
        await session.startCapture(startTimer: false) { payload in
            committedPayloads.append(payload)
            return nil
        }
        for poseIdx in 0..<3 {
            #expect(session.currentPoseIndex == poseIdx)
            for frame in 0..<4 {
                session.ingestVerifiedFrame(
                    width: 640,
                    height: 480,
                    meanLuma: 0.45 + Double(poseIdx) * 0.05,
                    lumaVariance: 0.04,
                    featureBins: Array(repeating: 0.35 + Double(frame) * 0.05, count: 12)
                )
            }
            // Before 1.5s elapses, pose MUST still be capturing
            session.advanceTick(dt: 0.8)
            #expect(session.currentPoseIndex == poseIdx)
            #expect(session.completedPoses.count == poseIdx)

            // Finish the 1.5s pose duration -> verifies pose and advances (or commits on pose 3)
            session.advanceTick(dt: 0.75)
        }

        // Wait briefly for the final async commit Task spawned on pose 3 completion
        for _ in 0..<20 where session.phase != FaceCalibrationSession.phaseCompleted {
            try? await Task.sleep(for: .milliseconds(20))
        }

        #expect(session.hasVerifiedAllPoses == true)
        #expect(session.phase == FaceCalibrationSession.phaseCompleted)
        #expect(session.completedPoses.count == 3)
        #expect(session.totalCapturedFrames == 12)
        #expect(committedPayloads.count == 1)
        let savedPoses = committedPayloads.first?["poses_completed"] as? [String] ?? []
        #expect(savedPoses == ["look_center", "turn_left", "turn_right"])
        let accuracy = committedPayloads.first?["accuracy_receipt"] as? [String: Any]
        #expect((accuracy?["sample_count"] as? Int) == 12)
        #expect((accuracy?["pose_count"] as? Int) == 3)
        // Camera bus MUST be released immediately once capture finishes
        #expect(goodBackend.isRunning == false)
        #expect(bus.snapshot().subscriberCount == 0)

        // 3. Stalled camera (0 frames past timeout) fails cleanly instead of faking Ready
        await session.startCapture(startTimer: false) { _ in nil }
        session.advanceTick(dt: 3.1)
        #expect(session.phase == FaceCalibrationSession.phaseFailed)
        #expect(goodBackend.isRunning == false)
    }

    @MainActor
    @Test func faceRecognitionSetupSheetRendersInLightAndDarkModes() {
        _ = NSApplication.shared
        let controller = ProfileSetupController.previewSample()
        let backend = MockFaceCameraBackend(devices: [
            CameraDeviceDescriptor(uniqueID: "mac-cam", localizedName: "FaceTime HD Camera", isBuiltIn: true),
        ])
        let bus = SharedCameraBus(config: .default, backend: backend)
        let session = FaceCalibrationSession(busFactory: { bus }, permissionChecker: { true })

        for scheme in [ColorScheme.dark, ColorScheme.light] {
            let view = FaceRecognitionSetupSheet(controller: controller, session: session)
                .environment(\.colorScheme, scheme)
            let renderer = ImageRenderer(content: view)
            renderer.scale = 1
            let image = renderer.cgImage
            #expect(image != nil, "FaceRecognitionSetupSheet failed to render in \(scheme)")
            #expect((image?.width ?? 0) >= 400)
        }
    }
}
