// Phase 3.3 Settings Panel: Shared OBS-Safe Camera Bus, Ridge Eye Gaze, Hard/Double/Triple/N-Blink,
// Face/Head/Hand Detectors, 5-Point 5-Second Calibration, and Toggleable ON/OFF Eye Cursor.
//
// Separate file — does NOT touch PopoverView.swift, AppState.swift, ProviderLogoView.swift, or SoundFeedbackEngine.swift.
// 100% open JSON DATA (trillion.gesture-bindings.v3 + trillion.camera-bus.v1 + trillion.gaze-cursor.v1) — ZERO closed enums,
// ZERO hardcoded HOME paths!

import AppKit
import AVFoundation
import Foundation
import SharedCameraBus
import SwiftUI
import XdiveClient
import XdiveCore

// MARK: - Plain-English Open-DATA Label Formatters (ZERO Closed Enums)

enum MultimodalGazeLabels {
    private static let knownActionLabels: [String: String] = [
        "pointer.click_at_gaze": "Click where you look",
        "pointer.double_click_at_gaze": "Double-click where you look",
        "pointer.secondary_click_at_gaze": "Right-click where you look",
        "pointer.secondary_click": "Right-click",
        "pointer.scroll": "Scroll",
        "pointer.down": "Press pointer",
        "pointer.drag": "Drag pointer",
        "pointer.up": "Release pointer",
        "pointer.primary_engage": "Primary click or drag",
        "decision.approve": "Approve prompt",
        "decision.confirm": "Confirm prompt",
        "decision.dismiss": "Dismiss prompt",
        "decision.focus": "Focus prompt",
        "decision.cycle": "Next prompt",
        "gaze_cursor.toggle_visibility": "Show or hide eye pointer",
        "gaze_speech.resolve_and_focus": "Focus what you look at",
        "control.emergency_stop": "Stop everything",
        "tracking.toggle_pause": "Pause or resume tracking",
        "cursor.grab_actor": "Grab teammate pointer",
        "space_layer.cycle_lens": "Switch layer view",
        "attention.point_focus": "Point and focus",
        "talk.toggle": "Toggle push-to-talk",
        "coordinator.focus": "Focus Coordinator",
        "audio.mute_all": "Mute all audio",
        "canvas.pan": "Pan canvas",
        "canvas.zoom": "Zoom canvas",
        "canvas.focus": "Focus canvas item",
        "canvas.fit_view": "Fit canvas to view",
        "canvas.stop_pan": "Stop panning",
        "viewport.steer": "Steer view",
        "viewport_3d.steer": "Steer view",
        "viewport_3d.zoom": "Zoom 3D view",
        "viewport_3d.aim": "Aim 3D view",
        "viewport_3d.reset_camera": "Reset 3D camera",
        "viewport_3d.stop": "Stop 3D motion",
        "viewport_3d.throttle_or_orbit": "Orbit 3D view",
    ]

    static func actionLabel(for rawAction: String) -> String {
        let trimmed = rawAction.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "Custom action" }
        let normalized = trimmed.lowercased()
        if let known = knownActionLabels[normalized] {
            return known
        }
        var parts = trimmed
            .split(whereSeparator: { $0 == "." || $0 == ":" })
            .map { segment -> String in
                segment
                    .replacingOccurrences(of: "_", with: " ")
                    .replacingOccurrences(of: "-", with: " ")
                    .split(whereSeparator: \.isWhitespace)
                    .joined(separator: " ")
            }
            .filter { !$0.isEmpty }
        if parts.count > 1,
           let first = parts.first?.lowercased(),
           first == "custom" || first == "action" {
            parts.removeFirst()
        }
        let formatted = parts.map { sentenceCase($0) }.joined(separator: " · ")
        return formatted.isEmpty ? "Custom action" : formatted
    }

    static func skinLabel(for skin: GazeCursorSkinOption) -> String {
        switch skin.id.lowercased() {
        case "reticle": return "Reticle"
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
        let off = "Calibrated · off by about \(Int(receipt.meanErrorPx.rounded())) px"
        return receipt.canClick ? off : off + ", too far to click with your eyes"
    }

    private static func sentenceCase(_ raw: String) -> String {
        guard let first = raw.first else { return raw }
        return String(first).uppercased() + raw.dropFirst()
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
    @Published var cameraConfig: CameraBusConfig
    @Published var discoveredCameras: [(device: CameraDeviceDescriptor, excluded: Bool)] = []
    @Published var cameraAuthStatus: AVAuthorizationStatus = AVCaptureDevice.authorizationStatus(for: .video)
    @Published var detectors: [OpenMultimodalDetectorRow] = []
    @Published var customBlinkCount: Int = 4
    @Published var customBlinkAction: String = ""
    @Published var customSkinIDDraft: String = ""
    @Published var statusNote: String = ""
    @Published var calibrationFailed = false
    @Published var handGesturesEnabled: Bool = false

    let gazeState: GazeCursorState
    let cameraBus: SharedCameraBus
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
        gesturesFileURL: URL? = nil,
        gazeCursorFileURL: URL? = nil,
        cameraBusFileURL: URL? = nil
    ) {
        self.gazeState = gazeState ?? .shared
        self.gesturesFileURL = gesturesFileURL ?? Self.homeURL(Self.gazeGesturesRelativePath)
        self.gazeCursorFileURL = gazeCursorFileURL ?? Self.homeURL(Self.gazeCursorRelativePath)
        self.cameraBusFileURL = cameraBusFileURL ?? Self.homeURL(Self.cameraBusRelativePath)
        let initialCamCfg = Self.loadCameraBusConfig(from: self.cameraBusFileURL)
        self.cameraConfig = initialCamCfg
        self.cameraBus = SharedCameraBus(config: initialCamCfg)
        self.visionTracker = VisionMultimodalTracker.shared
        loadCursorSkinsFromData()
        loadGazeCursorStateFromDisk()
        loadDetectorsFromData()
        syncVisionBindings()
        refreshCameras()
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
        visionTracker.syncWithPreferences(gazeEnabled: gazeState.gazeEnabled, handEnabled: enabled)
    }

    func refreshCameras() {
        cameraAuthStatus = AVCaptureDevice.authorizationStatus(for: .video)
        discoveredCameras = cameraBus.listAllDevicesWithSafety()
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
        var next = cameraConfig
        next.preferredDeviceUID = uid
        cameraConfig = next
        try? cameraBus.updateConfig(next)
        saveCameraBusConfig(next)
        refreshCameras()
    }

    func setGazeEnabled(_ enabled: Bool) {
        gazeState.gazeEnabled = enabled
        saveGazeCursorStateToDisk()
        visionTracker.syncWithPreferences(gazeEnabled: enabled, handEnabled: handGesturesEnabled)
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
        statusNote = "Added \(count)-blink action: \(MultimodalGazeLabels.actionLabel(for: action))"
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
        detectors = rows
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
    @StateObject private var store = MultimodalGazeGesturesStore()
    @ObservedObject private var gaze: GazeCursorState = .shared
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
                subtitle: "Built-in camera preferred",
                symbol: "video"
            )
        ]
        for (idx, entry) in store.discoveredCameras.enumerated() {
            list.append(
                ScreenLookDropdownOption(
                    value: entry.device.uniqueID,
                    label: entry.device.localizedName,
                    subtitle: entry.excluded ? "Skipped automatically" : nil,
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
        VStack(alignment: .leading, spacing: SettingsMetrics.sectionSpacing) {
            SettingsSection(title: "Eye tracking & blinks") {
                SettingsToggleRow(
                    title: "Eye gaze & blink gestures",
                    subtitle: "Uses your camera for eye tracking, blinks, and head gestures.",
                    isOn: Binding(
                        get: { gaze.gazeEnabled },
                        set: { store.setGazeEnabled($0) }
                    )
                )

                SettingsToggleRow(
                    title: "Hand gestures",
                    subtitle: "Detect pinch, open palm, two-finger tap, point & hold, and wrist flick.",
                    isOn: Binding(
                        get: { store.handGesturesEnabled },
                        set: { store.setHandGesturesEnabled($0) }
                    )
                )

                SettingsToggleRow(
                    title: "Show live eye cursor",
                    subtitle: "Turn off anytime — eye tracking and blinks keep working silently in the background.",
                    isOn: Binding(
                        get: { gaze.showGazeCursor },
                        set: { store.setShowGazeCursor($0) }
                    )
                )

                SettingsRow(
                    title: "Eye cursor skin",
                    subtitle: "Pick how the pointer looks on screen"
                ) {
                    if cursorSkinOptions.count <= 3 {
                        SettingsSegmentedControl(
                            selection: activeSkinSelection,
                            options: cursorSkinOptions,
                            accessibilityLabel: "Eye cursor skin"
                        )
                        .frame(width: 248)
                    } else {
                        ScreenLookDropdown(
                            selection: activeSkinSelection,
                            simpleOptions: cursorSkinOptions,
                            placeholder: "Select skin",
                            minWidth: 168,
                            maxWidth: 236,
                            popoverMinWidth: 248,
                            accessibilityLabel: "Eye cursor skin"
                        )
                    }
                }

                SettingsRow(
                    title: "Camera",
                    subtitle: store.cameraAuthStatus == .denied || store.cameraAuthStatus == .restricted
                        ? "Camera access is off — allow xdive in System Settings"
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
                .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
                    store.refreshCameras()
                }

                SettingsRow(
                    title: "Calibration",
                    subtitle: calibrationSubtitle
                ) {
                    if gaze.calibrationActive {
                        ScreenLookTactileButton(
                            title: "Cancel",
                            variant: .secondary,
                            tooltip: "Cancel eye tracking calibration"
                        ) {
                            gaze.cancelCalibration()
                        }
                    } else {
                        ScreenLookTactileButton(
                            title: "Calibrate",
                            variant: .secondary,
                            tooltip: "Look at 5 dots on screen to calibrate eye tracking"
                        ) {
                            store.startQuickCalibration()
                        }
                    }
                }
            }
            .onAppear {
                store.refreshCameras()
            }

            SettingsSection(title: "Blink & face actions") {
                ForEach(store.detectors) { det in
                    SettingsToggleRow(
                        title: det.label,
                        subtitle: MultimodalGazeLabels.actionLabel(for: det.action),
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
                                accessibilityLabel: "Blink count"
                            )
                            ScreenLookTextField(
                                placeholder: "Action (e.g. Confirm prompt)",
                                text: $store.customBlinkAction
                            )
                            ScreenLookTactileButton(title: "Cancel", variant: .secondary) {
                                showingAddBlinkForm = false
                            }
                            ScreenLookTactileButton(title: "Add", variant: .primary) {
                                store.addCustomNBlinkDetector()
                                store.customBlinkAction = ""
                                showingAddBlinkForm = false
                            }
                        }
                    }
                    .padding(.horizontal, ScreenLookMetrics.rowHorizontalPadding)
                    .padding(.vertical, 10)
                } else {
                    SettingsRow(
                        title: "Custom blink",
                        subtitle: "Bind a blink sequence to any action"
                    ) {
                        ScreenLookTactileButton(
                            title: "Add blink",
                            symbol: "plus",
                            variant: .secondary,
                            tooltip: "Add a custom multi-blink action"
                        ) {
                            withAnimation(Theme.Motion.snappy) {
                                showingAddBlinkForm = true
                            }
                        }
                    }
                }
            }
        }
    }
}
