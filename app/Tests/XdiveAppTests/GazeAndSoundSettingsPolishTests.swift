import AppKit
import Foundation
import SwiftUI
import Testing
import XdiveClient
@testable import XdiveApp

@Suite(.serialized) struct GazeAndSoundSettingsPolishTests {
    // MARK: - 1. Open-DATA Action Label & Skin Label Formatters (ZERO Closed Enums)

    @Test func actionAndSkinLabelFormattersMapKnownAndSyntheticOpenDataIDs() {
        #expect(MultimodalGazeLabels.actionLabel(for: "pointer.click_at_gaze") == "Click where you look")
        #expect(MultimodalGazeLabels.actionLabel(for: "pointer.double_click_at_gaze") == "Double-click where you look")
        #expect(MultimodalGazeLabels.actionLabel(for: "pointer.secondary_click_at_gaze") == "Right-click where you look")
        #expect(MultimodalGazeLabels.actionLabel(for: "pointer.scroll") == "Scroll")
        #expect(MultimodalGazeLabels.actionLabel(for: "decision.approve") == "Approve prompt")
        #expect(MultimodalGazeLabels.actionLabel(for: "decision.confirm") == "Confirm prompt")
        #expect(MultimodalGazeLabels.actionLabel(for: "decision.dismiss") == "Dismiss prompt")
        #expect(MultimodalGazeLabels.actionLabel(for: "gaze_cursor.toggle_visibility") == "Show or hide eye pointer")
        #expect(MultimodalGazeLabels.actionLabel(for: "gaze_speech.resolve_and_focus") == "Focus what you look at")
        #expect(MultimodalGazeLabels.actionLabel(for: "control.emergency_stop") == "Stop everything")

        // Case-insensitive & whitespace-tolerant matching on known actions
        #expect(MultimodalGazeLabels.actionLabel(for: "  POINTER.CLICK_AT_GAZE ") == "Click where you look")

        // Synthetic open-DATA custom action IDs (proves zero closed enums and zero raw code slugs)
        let syntheticNamespaced = MultimodalGazeLabels.actionLabel(for: "workspace.open_daily_notes")
        #expect(syntheticNamespaced == "Workspace · Open daily notes")
        #expect(!syntheticNamespaced.contains("_"))
        #expect(!syntheticNamespaced.contains("."))

        let syntheticCustomPrefix = MultimodalGazeLabels.actionLabel(for: "custom.toggle_studio_lamp")
        #expect(syntheticCustomPrefix == "Toggle studio lamp")
        #expect(!syntheticCustomPrefix.contains("_"))

        let syntheticFlat = MultimodalGazeLabels.actionLabel(for: "jump-to-inbox_now")
        #expect(syntheticFlat == "Jump to inbox now")

        #expect(MultimodalGazeLabels.actionLabel(for: "   ") == "Custom action")

        // Skin labels strip "Fovea" jargon cleanly and preserve custom open-DATA skins
        for skin in GazeCursorSkinOption.defaultSkins {
            let label = MultimodalGazeLabels.skinLabel(for: skin)
            #expect(!label.localizedCaseInsensitiveContains("fovea"))
        }
        #expect(MultimodalGazeLabels.skinLabel(for: GazeCursorSkinOption.defaultSkins[0]) == "Reticle")
        #expect(MultimodalGazeLabels.skinLabel(for: GazeCursorSkinOption.defaultSkins[1]) == "Soft Dot")
        #expect(MultimodalGazeLabels.skinLabel(for: GazeCursorSkinOption.defaultSkins[2]) == "Halo Ring")

        let customSkin = GazeCursorSkinOption(id: "prism_ring", label: "Prism Ring")
        #expect(MultimodalGazeLabels.skinLabel(for: customSkin) == "Prism Ring")
    }

    // MARK: - 2. Plain-English Calibration Formatting

    @Test func calibrationFormatterEmitsCleanPlainEnglishCopy() {
        func measured(_ px: Double) -> GazeCalibrationReceipt {
            GazeCalibrationReceipt(pointCount: 5, meanErrorPx: px, correction: GazeCorrection(x: [1, 0, 0], y: [0, 1, 0]),
                                   calibratedAtISO: "2026-12-21T00:00:00Z")
        }
        #expect(MultimodalGazeLabels.calibrationSummary(for: measured(41.6)) == "Calibrated · off by about 42 px")
        #expect(MultimodalGazeLabels.calibrationSummary(for: measured(210)) == "Calibrated · off by about 210 px, too far to click with your eyes")
    }

    @MainActor
    @Test func aClickByEyeWaitsForACalibrationThatIsCloseEnough() throws {
        let gaze = GazeCursorState.shared
        let before = (gaze.gazeEnabled, gaze.lastCalibrationReceipt, gaze.livePoint)
        defer { (gaze.gazeEnabled, gaze.lastCalibrationReceipt, gaze.livePoint) = before }
        let state = AppState(store: try #require(UserDefaults(suiteName: "gaze-\(UUID().uuidString)")))
        let clicks = try #require(state.gazeClicks as? RecordingPoster, "a test never clicks on the real screen")
        func calibrated(_ px: Double) -> GazeCalibrationReceipt {
            GazeCalibrationReceipt(pointCount: 5, meanErrorPx: px, correction: GazeCorrection(x: [1, 0, 0], y: [0, 1, 0]), calibratedAtISO: "")
        }
        gaze.gazeEnabled = true
        gaze.livePoint = CGPoint(x: 300, y: 200)
        for notReady in [nil, calibrated(400)] {
            gaze.lastCalibrationReceipt = notReady
            state.runTrigger("pointer.click_at_gaze")
        }
        #expect(clicks.log.isEmpty)

        gaze.lastCalibrationReceipt = calibrated(60)
        state.runTrigger("pointer.click_at_gaze")
        #expect(clicks.log.map(\.0.kind) == [.mouseMove, .mouseDown, .mouseUp])
        #expect(clicks.log.allSatisfy { $0.0.x == 300 && $0.0.y == 200 })
        clicks.clear()
        state.runTrigger("pointer.double_click_at_gaze")
        #expect(clicks.log.last?.0.clickState == 2)
        clicks.clear()
        state.runTrigger("pointer.secondary_click_at_gaze")
        #expect(clicks.log.last?.0.button == .right)
        gaze.gazeEnabled = false
        clicks.clear()
        state.runTrigger("pointer.click_at_gaze")
        #expect(clicks.log.isEmpty)
    }

    // MARK: - 3. Item #20 P0: Tactile Slider Prevents Window Background Drag & Focus Trap

    @MainActor
    @Test func tactileSliderInteractionViewBlocksWindowDragAndFocusTrapping() throws {
        _ = NSApplication.shared
        let interactionView = ScreenLookSliderInteractionNSView(frame: NSRect(x: 0, y: 0, width: 140, height: 22))
        #expect(interactionView.mouseDownCanMoveWindow == false)
        #expect(interactionView.acceptsFirstResponder == false)
        #expect(interactionView.acceptsFirstMouse(for: nil) == true)

        // Verify slider renders cleanly in Light & Dark modes with zero placeholder distortion
        for scheme in [ColorScheme.light, ColorScheme.dark] {
            let slider = ScreenLookTactileSlider(
                value: .constant(0.65),
                in: 0...1,
                accessibilityLabel: "Sound effects volume"
            )
            .frame(width: 140)
            .padding(8)
            .environment(\.colorScheme, scheme)

            let renderer = ImageRenderer(content: slider)
            renderer.scale = 2
            let cg = try #require(renderer.cgImage, "failed rendering ScreenLookTactileSlider in \(scheme)")
            #expect(cg.width >= 280 && cg.height >= 44)
        }
    }

    // MARK: - 4. Item #21: Selecting a Sound Pack Immediately Plays a One-Shot Preview

    @MainActor
    @Test func selectingSoundPackTriggersImmediateOneShotPreview() {
        let suite = "ai.xdive.tests.sound-pack-preview.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        defer { defaults.removePersistentDomain(forName: suite) }

        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        try? FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let engine = SoundFeedbackEngine(defaults: defaults, userSoundsDir: tempDir)
        engine.enabled = true
        engine.packID = "crisp-glass"

        var playedCount = 0
        var playedSources: [SoundCueResolvedSource] = []
        engine.playbackHook = { _, source, _ in
            playedCount += 1
            playedSources.append(source)
            return true
        }

        // Switching to a real pack triggers exactly one preview sound from the newly selected pack
        let didPreview = SoundEffectsSettingsActions.selectPack("soft-tactile", on: engine)
        #expect(didPreview == true)
        #expect(engine.packID == "soft-tactile")
        #expect(playedCount == 1)
        #expect(playedSources.count == 1)

        // Selecting the already-active pack does not double-play
        let repeated = SoundEffectsSettingsActions.selectPack("soft-tactile", on: engine)
        #expect(repeated == false)
        #expect(playedCount == 1)

        // Selecting silent pack never plays audio
        let silentResult = SoundEffectsSettingsActions.selectPack(SoundFeedbackEngine.silentPackID, on: engine)
        #expect(silentResult == false)
        #expect(playedCount == 1)
    }

    // MARK: - 5. Source Hygiene, Zero OBS/Sony Hardcoding & Canonical Screen Look Invariants

    @Test func eyeTrackingSoundAndSettingsCopyContainZeroRawJargonOrConfusingDefaults() throws {
        let appRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // XdiveAppTests
            .deletingLastPathComponent() // Tests
            .deletingLastPathComponent() // app
        let sourcesDir = appRoot.appendingPathComponent("Sources/XdiveApp")
        let sliderFile = appRoot.appendingPathComponent("Sources/XdiveClient/UI/ActorHoverGlanceCard.swift")

        let gazeSrc = try String(contentsOf: sourcesDir.appendingPathComponent("MultimodalGazeGesturesSection.swift"), encoding: .utf8)
        let profileControlsSrc = try String(contentsOf: sourcesDir.appendingPathComponent("ProfileControlsSettingsViews.swift"), encoding: .utf8)
        let settingsSrc = try String(contentsOf: sourcesDir.appendingPathComponent("SettingsView.swift"), encoding: .utf8)
        let sliderSrc = try String(contentsOf: sliderFile, encoding: .utf8)

        // Eye tracking section uses canonical Screen Look controls (zero raw switches / SecondaryButton / custom camera popover)
        #expect(!gazeSrc.contains(".toggleStyle(.switch)"))
        #expect(!gazeSrc.contains("SecondaryButton()"))
        #expect(!gazeSrc.contains("cameraPickerPopover"))
        #expect(gazeSrc.contains("SettingsSection(title: \"Eye tracking & blinks\")"))
        #expect(gazeSrc.contains("SettingsSection(title: \"Blink & face actions\")"))
        #expect(gazeSrc.contains("SettingsToggleRow("))
        #expect(gazeSrc.contains("SettingsSegmentedControl("))
        #expect(gazeSrc.contains("ScreenLookDropdown("))
        #expect(gazeSrc.contains("ScreenLookTactileButton("))
        #expect(gazeSrc.contains("title: \"Calibrate\""))
        #expect(gazeSrc.contains("Add blink"))
        #expect(gazeSrc.contains("Pick how the pointer looks on screen"))

        // Zero raw developer jargon and ZERO user-facing OBS/Sony/bus hardcoding in MultimodalGazeGesturesSection UI
        let viewStart = try #require(gazeSrc.range(of: "struct MultimodalGazeGesturesSection: View"))
        let gazeViewSrc = String(gazeSrc[viewStart.lowerBound...])
        for forbidden in [
            "Open DATA",
            "Camera bus",
            "Shared Camera Bus",
            "OBS",
            "Sony",
            "Saved JSON calibration",
            "+ N-Blink",
            "Eye gaze, blinks & shared camera",
            "Blink, wink, face & head detectors",
            "5s calibrate",
            "Calibrate (5s)",
            "5 second",
            "\\(det.modality) · \\(det.action)",
            "Fovea",
            "gaze_cursor.toggle_visibility",
        ] {
            #expect(!gazeViewSrc.contains(forbidden), "Forbidden string '\(forbidden)' leaked in MultimodalGazeGesturesSection view")
        }

        // Slider P0 fix invariants in ActorHoverGlanceCard.swift
        #expect(sliderSrc.contains("mouseDownCanMoveWindow: Bool { false }"))
        #expect(sliderSrc.contains(".focusEffectDisabled()"))

        // Sound effects & profile controls copy: zero confusing Default or raw technical subtitles
        #expect(profileControlsSrc.contains("title: \"When sounds play\""))
        #expect(profileControlsSrc.contains("label: \"Same as above\""))
        #expect(profileControlsSrc.contains("placeholder: \"Same as above\""))
        #expect(profileControlsSrc.contains("When chat is closed"))
        #expect(profileControlsSrc.contains("Built-in packs or your own audio files"))
        #expect(profileControlsSrc.contains("title: \"Choose file\""))
        #expect(profileControlsSrc.contains("SoundEffectsSettingsActions.selectPack"))
        for forbidden in [
            "Default play rule",
            "Default (\\(globalDesc.shortLabel))",
            "placeholder: \"Default\"",
            "Built-in 48 kHz packs",
            "Open ~/.xdive/sounds",
            "Choose File…",
            "gaze_cursor.toggle_visibility",
        ] {
            #expect(!profileControlsSrc.contains(forbidden), "Forbidden copy '\(forbidden)' leaked in ProfileControlsSettingsViews.swift")
        }

        // SettingsView shortcuts & voice dropdown labels
        #expect(settingsSrc.contains("title: \"Push-to-talk shortcut\""))
        #expect(settingsSrc.contains("label: \"Built-in voice\""))
        #expect(!settingsSrc.contains("Default talk shortcut"))
        #expect(!settingsSrc.contains("label: \"Default\""))
        #expect(!settingsSrc.contains("Default (Local Kokoro)"))
    }

    // MARK: - 6. Light & Dark Headless Render Proof

    @MainActor
    @Test func multimodalGazeGesturesSectionRendersCleanlyInLightAndDarkMode() throws {
        _ = NSApplication.shared
        for scheme in [ColorScheme.light, ColorScheme.dark] {
            let view = MultimodalGazeGesturesSection()
                .frame(width: 560)
                .padding(16)
                .environment(\.colorScheme, scheme)

            let renderer = ImageRenderer(content: view)
            renderer.scale = 2
            let cg = try #require(renderer.cgImage, "failed rendering MultimodalGazeGesturesSection in \(scheme)")
            #expect(cg.width >= 1000 && cg.height >= 400)
        }
    }
}
