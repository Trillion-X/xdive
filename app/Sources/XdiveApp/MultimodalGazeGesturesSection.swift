// Phase 3.3 Settings Panel: Shared OBS-Safe Camera Bus, Ridge Eye Gaze, Hard/Double/Triple/N-Blink,
// Face/Head/Hand Detectors, 5-Point 5-Second Calibration, and Toggleable ON/OFF Eye Cursor.
//
// Separate file — does NOT touch PopoverView.swift, AppState.swift, ProviderLogoView.swift, or SoundFeedbackEngine.swift.
// 100% open JSON DATA (trillion.gesture-bindings.v3 + trillion.camera-bus.v1 + trillion.gaze-cursor.v1) — ZERO closed enums,
// ZERO hardcoded HOME paths!

import AppKit
import AVFoundation
import Foundation
import ScreenLookMacChrome
import SharedCameraBus
import SwiftUI
import XdiveClient
import XdiveCore

// MARK: - Plain-English Open-DATA Label Formatters (ZERO Closed Enums)

enum MultimodalGazeLabels {
    static func skinLabel(for skin: GazeCursorSkinOption) -> String {
        switch skin.id.lowercased() {
        case "reticle": return "Crosshairs"
        case "soft_dot": return "Soft Dot"
        case "halo_ring": return "Halo Ring"
        case "gaze-fovea-ring": return "Ring"
        case "gaze-glass-halo": return "Glass Halo"
        case "gaze-minimal-dot": return "Subtle Dot"
        default:
            let cleaned = skin.label
                .replacingOccurrences(of: "Fovea ", with: "", options: .caseInsensitive)
                .replacingOccurrences(of: "fovea", with: "", options: .caseInsensitive)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return cleaned.isEmpty ? skin.label : cleaned
        }
    }

    static func calibrationSummary(for receipt: GazeCalibrationReceipt) -> String {
        let off = "Done · off by about \(Int(receipt.meanErrorPx.rounded())) dots of your screen"
        return receipt.canClick ? off : off + ", too far to click with your eyes"
    }
}

// MARK: - Open-DATA Detector Row

struct OpenMultimodalDetectorRow: Identifiable, Equatable, Codable {
    let id: String
    var label: String
    var modality: String
    var evaluator: String
    var action: String
    var enabled: Bool
    var blinkCount: Int?
}

struct GazeGesturesPersistenceDocument: Equatable, Codable {
    static let expectedSchema = "trillion.gaze-gestures.v1"
    var schema: String = Self.expectedSchema
    var detectors: [OpenMultimodalDetectorRow]
    var calibrated: Bool = false
}

// MARK: - Store (Persists to ~/.xdive/{gaze-cursor,camera-bus,gaze-gestures,gaze-calibration}.json)

@MainActor
final class MultimodalGazeGesturesStore: ObservableObject {
    /// The page and the gestures sheet over it show the same switch.
    static let shared = MultimodalGazeGesturesStore()

    @Published var cameraConfig: CameraBusConfig
    @Published var discoveredCameras: [(device: CameraDeviceDescriptor, excluded: Bool)] = []
    /// Read by `refreshCameras`. Asking macOS here would hold up the page while it is being built.
    @Published var cameraAuthStatus = AVAuthorizationStatus.notDetermined
    @Published var detectors: [OpenMultimodalDetectorRow] = []
    @Published var customBlinkCount: Int = 4
    @Published var customBlinkAction: String = ""
    @Published var customSkinIDDraft: String = ""
    @Published var statusNote: String = ""
    @Published var calibrationFailed = false
    @Published var handGesturesEnabled: Bool = false

    let gazeState: GazeCursorState
    let visionTracker: VisionMultimodalTracker
    private let gesturesFileURL: URL
    private let gazeCursorFileURL: URL
    private let cameraBusFileURL: URL

    private static let gazeCursorRelativePath = ".xdive/gaze-cursor.json"
    private static let gazeGesturesRelativePath = ".xdive/gaze-gestures.json"
    private static let cameraBusRelativePath = ".xdive/camera-bus.json"
    private static let defaultGesturesToolPath = "tools/share-cursors-between-people-and-computers/read-data/default-gestures.json"
    private static let cursorCollectionToolPath = "tools/agent-cursor/read-data/cursor-collection.json"
    private static let cameraBusToolPath = "tools/act-on-what-any-device-sees/read-data/camera-bus.json"

    init(
        gazeState: GazeCursorState? = nil,
        visionTracker: VisionMultimodalTracker? = nil,
        gesturesFileURL: URL? = nil,
        gazeCursorFileURL: URL? = nil,
        cameraBusFileURL: URL? = nil
    ) {
        self.gazeState = gazeState ?? .shared
        self.visionTracker = visionTracker ?? .shared
        self.gesturesFileURL = gesturesFileURL ?? Self.homeURL(Self.gazeGesturesRelativePath)
        self.gazeCursorFileURL = gazeCursorFileURL ?? Self.homeURL(Self.gazeCursorRelativePath)
        self.cameraBusFileURL = cameraBusFileURL ?? Self.homeURL(Self.cameraBusRelativePath)
        self.cameraConfig = Self.loadCameraBusConfig(from: self.cameraBusFileURL)
        self.visionTracker.useCamera(cameraConfig)
        loadSaved()
    }

    /// xdive has started: a switch that was left on starts capturing immediately (and asks once if camera access is notDetermined).
    func goOn() {
        guard gazeState.gazeEnabled || handGesturesEnabled else { return }
        switch visionTracker.permission() {
        case .authorized:
            syncCamera()
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .video) { granted in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    await self.refreshCameras()
                    if granted { self.syncCamera() }
                    DirectPlaneRuntime.shared.refreshCapabilities()
                }
            }
        case .denied, .restricted:
            break
        @unknown default:
            syncCamera()
        }
    }

    private func syncCamera() {
        visionTracker.syncWithPreferences(gazeEnabled: gazeState.gazeEnabled, handEnabled: handGesturesEnabled)
    }

    /// Reads the saved choices again, since other tools write them too, then the cameras.
    func refresh() async {
        loadSaved()
        await refreshCameras()
    }

    private func loadSaved() {
        loadCursorSkinsFromData()
        loadGazeCursorStateFromDisk()
        loadDetectorsFromData()
        syncVisionBindings()
    }

    private func syncVisionBindings() {
        visionTracker.updateBindings(
            detectors.map {
                MultimodalGestureBinding(
                    id: $0.id,
                    evaluator: $0.evaluator,
                    action: $0.action,
                    enabled: $0.enabled,
                    blinkCount: $0.blinkCount
                )
            }
        )
    }

    func setHandGesturesEnabled(_ enabled: Bool) {
        handGesturesEnabled = enabled
        saveGazeCursorStateToDisk()
        syncCamera()
    }

    /// macOS can take most of a second to list the cameras, so it is never asked on the main thread.
    func refreshCameras() async {
        let leftOut = cameraConfig.excludeDevicePatterns
        (cameraAuthStatus, discoveredCameras) = await Task.detached {
            (AVCaptureDevice.authorizationStatus(for: .video),
             CameraDeviceSelector.discoverSystemDevices().map { ($0, CameraDeviceSelector.isExcluded($0, patterns: leftOut)) })
        }.value
    }

    func openCameraPrivacySettings() {
        PermissionsModel.open("Privacy_Camera")
    }

    var selectedCameraName: String {
        let eligible = discoveredCameras.filter { !$0.excluded }.map(\.device)
        if let selected = CameraDeviceSelector.select(from: eligible, config: cameraConfig) {
            return selected.localizedName
        }
        if let preferred = cameraConfig.preferredDeviceUID,
           let matched = discoveredCameras.first(where: { $0.device.uniqueID == preferred }) {
            return matched.device.localizedName
        }
        return "No camera available"
    }

    func selectCamera(uid: String?) {
        // The Settings picker and service updates take the same path.
        guard cameraConfig.preferredDeviceUID != uid else { return }
        var next = cameraConfig
        next.preferredDeviceUID = uid
        cameraConfig = next
        visionTracker.useCamera(next)
        saveCameraBusConfig(next)
        Task { await refreshCameras() }
    }

    func setGazeEnabled(_ enabled: Bool) {
        gazeState.gazeEnabled = enabled
        saveGazeCursorStateToDisk()
        syncCamera()
    }

    func setShowGazeCursor(_ show: Bool) {
        // Strictly independent: hiding cursor pixels NEVER disables eye gaze tracking or blinks!
        gazeState.showGazeCursor = show
        saveGazeCursorStateToDisk()
    }

    func selectCursorSkin(_ skinID: String) {
        let trimmed = skinID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        if !gazeState.availableSkins.contains(where: { $0.id.caseInsensitiveCompare(trimmed) == .orderedSame }) {
            gazeState.availableSkins.append(GazeCursorSkinOption(id: trimmed, label: trimmed.replacingOccurrences(of: "_", with: " ").capitalized))
        }
        gazeState.activeSkinID = trimmed
        saveGazeCursorStateToDisk()
    }

    func toggleDetector(id: String, enabled: Bool) {
        guard let idx = detectors.firstIndex(where: { $0.id == id }) else { return }
        detectors[idx].enabled = enabled
        syncVisionBindings()
        saveDetectorsToDisk()
    }

    func addCustomNBlinkDetector() {
        let count = max(2, min(9, customBlinkCount))
        let id = "blink_\(count)x"
        let action = customBlinkAction.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? "pointer.click_at_gaze"
            : customBlinkAction.trimmingCharacters(in: .whitespacesAndNewlines)
        let row = OpenMultimodalDetectorRow(
            id: id,
            label: "\(count) blinks",
            modality: "eye",
            evaluator: "blink_sequence",
            action: action,
            enabled: true,
            blinkCount: count
        )
        if let idx = detectors.firstIndex(where: { $0.id == id }) {
            detectors[idx] = row
        } else {
            detectors.append(row)
        }
        syncVisionBindings()
        saveDetectorsToDisk()
        statusNote = "Added \(count)-blink action: \(TriggerAction.name(of: action))"
    }

    func startQuickCalibration() {
        calibrationFailed = false
        if !gazeState.gazeEnabled { setGazeEnabled(true) }  // the camera has to see the eyes
        statusNote = "Look at each dot as it appears…"
        gazeState.startFivePointCalibration { [weak self] receipt in
            Task { @MainActor [weak self] in
                self?.calibrationFailed = receipt == nil
                self?.statusNote = receipt.map(MultimodalGazeLabels.calibrationSummary) ?? "Couldn't follow your eyes. Face the camera in good light and try again."
            }
        }
    }

    // MARK: - Open-DATA Loaders & Persistence (Zero Hardcoded HOME Paths)

    private static func homeURL(_ relative: String) -> URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(relative)
    }

    private static func loadCameraBusConfig(from overrideURL: URL) -> CameraBusConfig {
        if let data = try? Data(contentsOf: overrideURL),
           let cfg = try? CameraBusConfig.load(from: data) {
            return cfg
        }
        if let data = OpenToolDataLocator.discoverJSON(relativePath: cameraBusToolPath),
           let cfg = try? CameraBusConfig.load(from: data) {
            return cfg
        }
        return .default
    }

    private func saveCameraBusConfig(_ cfg: CameraBusConfig) {
        let url = cameraBusFileURL
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? enc.encode(cfg) {
            try? data.write(to: url, options: .atomic)
        }
    }

    private func loadCursorSkinsFromData() {
        var skins = GazeCursorSkinOption.defaultSkins
        var seen = Set(skins.map { $0.id.lowercased() })
        if let data = OpenToolDataLocator.discoverJSON(relativePath: Self.cursorCollectionToolPath),
           let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let presets = json["presets"] as? [String: [String: Any]] {
            for (id, spec) in presets.sorted(by: { $0.key < $1.key }) {
                let category = (spec["category"] as? String) ?? ""
                guard category == "gaze", seen.insert(id.lowercased()).inserted else { continue }
                let label = (spec["label"] as? String) ?? id
                let glow = (spec["glowColor"] as? String) ?? "#22D3EE"
                let layers = spec["layers"] as? [[String: Any]] ?? []
                let hasGlow = layers.contains(where: { ($0["kind"] as? String) == "radial_glow" })
                let ringR = layers.first(where: { ($0["kind"] as? String) == "ring" })?["radius_px"] as? Double ?? 16.0
                let dotR = layers.first(where: { ($0["kind"] as? String) == "dot" })?["radius_px"] as? Double ?? 2.5
                skins.append(GazeCursorSkinOption(
                    id: id,
                    label: label,
                    accentHex: glow,
                    radiusPx: ringR,
                    strokeWidthPx: 2.0,
                    dotRadiusPx: dotR,
                    hasGlow: hasGlow
                ))
            }
        }
        gazeState.availableSkins = skins
    }

    private func loadDetectorsFromData() {
        var rows: [OpenMultimodalDetectorRow] = []
        if let data = OpenToolDataLocator.discoverJSON(relativePath: Self.defaultGesturesToolPath),
           let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let dict = json["detectors"] as? [String: [String: Any]] {
            for (id, spec) in dict.sorted(by: { $0.key < $1.key }) {
                let label = (spec["label"] as? String) ?? id.replacingOccurrences(of: "_", with: " ").capitalized
                let modality = (spec["modality"] as? String) ?? "eye"
                let evaluator = (spec["evaluator"] as? String) ?? "custom"
                let action = (spec["action"] as? String) ?? ""
                let enabled = (spec["enabled"] as? Bool) ?? true
                let count = spec["count"] as? Int
                rows.append(OpenMultimodalDetectorRow(
                    id: id,
                    label: label,
                    modality: modality,
                    evaluator: evaluator,
                    action: action,
                    enabled: enabled,
                    blinkCount: count
                ))
            }
        }
        if rows.isEmpty {
            rows = [
                OpenMultimodalDetectorRow(id: "hard_blink", label: "Hard blink", modality: "eye", evaluator: "blink_hold", action: "pointer.click_at_gaze", enabled: true, blinkCount: nil),
                OpenMultimodalDetectorRow(id: "double_blink", label: "Double blink", modality: "eye", evaluator: "blink_sequence", action: "pointer.double_click_at_gaze", enabled: true, blinkCount: 2),
                OpenMultimodalDetectorRow(id: "triple_blink", label: "Triple blink", modality: "eye", evaluator: "blink_sequence", action: "decision.approve", enabled: true, blinkCount: 3),
                OpenMultimodalDetectorRow(id: "left_wink", label: "Left wink", modality: "eye", evaluator: "wink", action: "pointer.secondary_click_at_gaze", enabled: true, blinkCount: nil),
            ]
        }
        if let savedData = try? Data(contentsOf: gesturesFileURL),
           let savedDoc = try? JSONDecoder().decode(GazeGesturesPersistenceDocument.self, from: savedData) {
            for savedRow in savedDoc.detectors {
                if let idx = rows.firstIndex(where: { $0.id == savedRow.id }) {
                    rows[idx] = savedRow
                } else {
                    rows.append(savedRow)
                }
            }
        }
        // The shared file also names gestures no xdive can see yet. A switch for one would do nothing.
        detectors = rows.filter { VisionMultimodalTracker.sees.contains($0.evaluator) }
    }

    private func saveDetectorsToDisk() {
        let url = gesturesFileURL
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let doc = GazeGesturesPersistenceDocument(
            schema: GazeGesturesPersistenceDocument.expectedSchema,
            detectors: detectors,
            calibrated: gazeState.lastCalibrationReceipt != nil
        )
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? enc.encode(doc) {
            try? data.write(to: url, options: .atomic)
        }
    }

    private func loadGazeCursorStateFromDisk() {
        let url = gazeCursorFileURL
        guard let data = try? Data(contentsOf: url),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return
        }
        if let ge = json["gaze_enabled"] as? Bool { gazeState.gazeEnabled = ge }
        if let he = json["hand_gestures_enabled"] as? Bool { handGesturesEnabled = he }
        if let sc = json["show_gaze_cursor"] as? Bool { gazeState.showGazeCursor = sc }
        if let skin = json["active_preset"] as? String, !skin.isEmpty {
            selectCursorSkin(skin)
        }
    }

    private func saveGazeCursorStateToDisk() {
        let url = gazeCursorFileURL
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let payload: [String: Any] = [
            "schema": "trillion.gaze-cursor.v1",
            "gaze_enabled": gazeState.gazeEnabled,
            "hand_gestures_enabled": handGesturesEnabled,
            "show_gaze_cursor": gazeState.showGazeCursor,
            "active_preset": gazeState.activeSkinID,
            "cursor_actor_id": "actor:person",
            "cursor_kind": "gaze",
        ]
        if let data = try? JSONSerialization.data(withJSONObject: payload, options: [.prettyPrinted, .sortedKeys]) {
            try? data.write(to: url, options: .atomic)
        }
    }
}

// MARK: - Settings Section View (Canonical Screen Look Primitives)

struct MultimodalGazeGesturesSection: View {
    @ObservedObject private var store = MultimodalGazeGesturesStore.shared
    @ObservedWhileSeen private var gaze: GazeCursorState = .shared
    @ViewState private var showingAddBlinkForm = false

    static func allCursorSkinOptions(from skins: [GazeCursorSkinOption]) -> [(value: String, label: String)] {
        skins.map { ($0.id, MultimodalGazeLabels.skinLabel(for: $0)) }
    }

    private var cursorSkinOptions: [(value: String, label: String)] {
        Self.allCursorSkinOptions(from: gaze.availableSkins)
    }

    private var activeSkinSelection: Binding<String> {
        Binding(
            get: {
                cursorSkinOptions.first(where: { $0.value.caseInsensitiveCompare(gaze.activeSkinID) == .orderedSame })?.value
                    ?? gaze.activeSkinID
            },
            set: { store.selectCursorSkin($0) }
        )
    }

    private var cameraOptions: [ScreenLookDropdownOption<String>] {
        var list: [ScreenLookDropdownOption<String>] = [
            ScreenLookDropdownOption(
                value: "",
                label: "Automatic",
                symbol: "video"
            )
        ]
        for (idx, entry) in store.discoveredCameras.enumerated() {
            list.append(
                ScreenLookDropdownOption(
                    value: entry.device.uniqueID,
                    label: entry.device.localizedName,
                    subtitle: entry.excluded ? "Left out by itself" : nil,
                    symbol: "video",
                    isDividerBefore: idx == 0
                )
            )
        }
        return list
    }

    private var calibrationSubtitle: String {
        if !store.statusNote.isEmpty, gaze.calibrationActive || store.calibrationFailed {
            return store.statusNote
        }
        if let receipt = gaze.lastCalibrationReceipt {
            return MultimodalGazeLabels.calibrationSummary(for: receipt)
        }
        if !store.statusNote.isEmpty {
            return store.statusNote
        }
        return "Look at 5 dots on screen. Clicking with your eyes works after this."
    }

    var body: some View {
        SettingsSection(title: "Eyes and hands") {
            SettingsToggleRow(
                title: "Control with your eyes",
                isOn: Binding(
                    get: { gaze.gazeEnabled },
                    set: { store.setGazeEnabled($0) }
                )
            )

            SettingsToggleRow(
                title: "Hand gestures",
                isOn: Binding(
                    get: { store.handGesturesEnabled },
                    set: { store.setHandGesturesEnabled($0) }
                )
            )

            SettingsToggleRow(
                title: "Show where I look",
                isOn: Binding(
                    get: { gaze.showGazeCursor },
                    set: { store.setShowGazeCursor($0) }
                )
            )
            .disabled(!gaze.gazeEnabled)
            .grayscale(gaze.gazeEnabled ? 0 : 1)

            SettingsRow(
                title: "How it looks"
            ) {
                if cursorSkinOptions.count <= 3 {
                    ScreenLookSegmentedControl(
                        selection: activeSkinSelection,
                        options: cursorSkinOptions,
                        accessibilityLabel: "How it looks"
                    )
                    .frame(width: 248)
                } else {
                    ScreenLookDropdown(
                        selection: activeSkinSelection,
                        simpleOptions: cursorSkinOptions,
                        placeholder: "Choose how it looks",
                        minWidth: 168,
                        maxWidth: 236,
                        popoverMinWidth: 248,
                        accessibilityLabel: "How it looks"
                    )
                }
            }
            .disabled(!gaze.gazeEnabled || !gaze.showGazeCursor)

            SettingsRow(
                title: "Camera",
                subtitle: store.cameraAuthStatus == .denied || store.cameraAuthStatus == .restricted
                    ? "xdive can't use your camera. Allow it in System Settings."
                    : store.selectedCameraName
            ) {
                HStack(spacing: 8) {
                    if store.cameraAuthStatus == .denied || store.cameraAuthStatus == .restricted {
                        ScreenLookTactileButton(
                            title: "Open Settings",
                            variant: .secondary,
                            tooltip: "Open System Settings → Privacy & Security → Camera"
                        ) {
                            store.openCameraPrivacySettings()
                        }
                    }
                    ScreenLookDropdown(
                        selection: Binding(
                            get: { store.cameraConfig.preferredDeviceUID ?? "" },
                            set: { picked in
                                store.selectCamera(uid: picked.isEmpty ? nil : picked)
                            }
                        ),
                        options: cameraOptions,
                        placeholder: "Automatic",
                        minWidth: 168,
                        maxWidth: 236,
                        popoverMinWidth: 248,
                        accessibilityLabel: "Camera"
                    )
                }
            }

            SettingsRow(
                title: "Practice with 5 dots",
                subtitle: calibrationSubtitle
            ) {
                if gaze.calibrationActive {
                    ScreenLookTactileButton(
                        title: "Cancel",
                        variant: .secondary,
                        tooltip: "Stop practicing"
                    ) {
                        gaze.cancelCalibration()
                    }
                } else {
                    ScreenLookTactileButton(
                        title: "Start",
                        variant: .secondary,
                        tooltip: "Look at 5 dots on your screen, so xdive learns where you look"
                    ) {
                        store.startQuickCalibration()
                    }
                }
            }
        }
        .refreshesWhenSeen(store.refresh)

        SettingsSection(title: "What blinks and faces do") {
            ForEach(store.detectors) { det in
                SettingsToggleRow(
                    title: det.label,
                    subtitle: TriggerAction.name(of: det.action),
                    isOn: Binding(
                        get: { det.enabled },
                        set: { store.toggleDetector(id: det.id, enabled: $0) }
                    )
                )
            }

            if showingAddBlinkForm {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 10) {
                        SettingsStepperControl(
                            value: $store.customBlinkCount,
                            range: 2...9,
                            valueText: "\(store.customBlinkCount)×",
                            accessibilityLabel: "How many blinks"
                        )
                        ScreenLookDropdown(
                            selection: $store.customBlinkAction,
                            options: TriggerAction.options(now: store.customBlinkAction),
                            placeholder: "What happens",
                            maxWidth: .infinity,
                            popoverMinWidth: 280,
                            accessibilityLabel: "What happens"
                        )
                        ScreenLookTactileButton(title: "Cancel", variant: .secondary) {
                            showingAddBlinkForm = false
                        }
                        ScreenLookTactileButton(title: "Add", variant: .primary) {
                            store.addCustomNBlinkDetector()
                            store.customBlinkAction = ""
                            showingAddBlinkForm = false
                        }
                        .disabled(store.customBlinkAction.isEmpty)
                    }
                }
                .padding(.horizontal, ScreenLookMetrics.rowHorizontalPadding)
                .padding(.vertical, 10)
            } else {
                SettingsRow(
                    title: "Your own"
                ) {
                    ScreenLookTactileButton(
                        title: "Add blink",
                        symbol: "plus",
                        variant: .secondary,
                        tooltip: "Choose what several blinks do"
                    ) {
                        withAnimation(Theme.Motion.snappy) {
                            showingAddBlinkForm = true
                        }
                    }
                }
            }
        }
        .disabled(!gaze.gazeEnabled)
        .grayscale(gaze.gazeEnabled ? 0 : 1)
    }
}
