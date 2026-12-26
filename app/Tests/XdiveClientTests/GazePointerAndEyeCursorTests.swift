import AppKit
import CoreGraphics
import Foundation
import SharedCameraBus
import SwiftUI
import Testing
@testable import XdiveClient

@Suite("Phase 3.1-3.3 Gaze Pointer Engine, Decide-Once ClickableProbe, OBS-Safe Bus & Toggleable Eye Cursor")
struct GazePointerAndEyeCursorTests {
    @Test("G4 Pre-onset 80ms rollback holds click coordinate within <= 2.0px under 60px downward iris pull")
    func preOnsetRollbackWithinTwoPixels() {
        var history = GazeTargetHistory(historyMs: 1500.0, anchorLookbackMs: 80.0, maxFreezeMs: 1200.0)
        let target = CGPoint(x: 640, y: 420)
        for i in 0..<15 {
            history.push(point: target, atMs: 1000.0 + Double(i) * 20.0, confidence: 0.95)
        }
        // Iris pulls downward 60px just 20ms before blink onset
        history.push(point: CGPoint(x: 640, y: 480), atMs: 1320.0, confidence: 0.80)
        let anchor = history.freezeForOnset(atMs: 1340.0, lookbackMs: 80.0)
        #expect(anchor != nil)
        let drift = hypot(Double((anchor?.x ?? 0) - target.x), Double((anchor?.y ?? 0) - target.y))
        #expect(drift <= 2.0)
        #expect(history.isFrozen(atMs: 1500.0) == true)
    }

    @Test("Isotropic 2D vector 1-Euro filter kills jitter and breaks out immediately on saccades")
    func oneEuroFilterSmoothingAndSaccadeBreakout() {
        var f = GazeOneEuroFilter2D(minCutoffHz: 0.9, beta: 0.012, saccadeVelocityPxPerSec: 1400.0)
        let p0 = f.filter(CGPoint(x: 500, y: 500), atMs: 0)
        let p1 = f.filter(CGPoint(x: 504, y: 500), atMs: 33)
        #expect((p1.x - p0.x) < 3.0)
        #expect(f.isSaccade == false)

        let p2 = f.filter(CGPoint(x: 1200, y: 500), atMs: 66)
        #expect(f.isSaccade == true)
        #expect(p2 == CGPoint(x: 1200, y: 500))
    }

    @Test("Yield-to-mouse (>12pt yields 600ms) and stuck-drag watchdog (2500ms) protect physical control")
    func yieldToMouseAndStuckDragSafety() {
        var history = GazeTargetHistory(yieldDeltaPt: 12.0, yieldMs: 600.0, stuckDragWatchdogMs: 2500.0)
        #expect(history.notePhysicalMouse(at: CGPoint(x: 100, y: 100), nowMs: 1000) == false)
        #expect(history.notePhysicalMouse(at: CGPoint(x: 105, y: 103), nowMs: 1020) == false)
        #expect(history.notePhysicalMouse(at: CGPoint(x: 130, y: 100), nowMs: 1040) == true)
        #expect(history.isYieldedToMouse(atMs: 1500) == true)
        #expect(history.isYieldedToMouse(atMs: 1700) == false)

        history.beginDrag(atMs: 2000)
        #expect(history.checkStuckDragTimeout(atMs: 4000) == false)
        #expect(history.checkStuckDragTimeout(atMs: 4550) == true)
    }

    @Test("Decide-Once ClickableProbe rejects oversized Electron panels, snaps cleanly, and invalidates on demand")
    func clickableProbeCompactAndDecideOnceCache() {
        #expect(GazeClickableProbe.isCompact(size: CGSize(width: 120, height: 36)) == true)
        #expect(GazeClickableProbe.isCompact(size: CGSize(width: 900, height: 600)) == false) // Electron panel rejected
        #expect(GazeClickableProbe.isCompact(size: CGSize(width: 500, height: 200)) == false) // area 100_000 > 90_000

        let probe = GazeClickableProbe()
        probe.replaceCache(
            targets: [
                GazeSnapTarget(frame: CGRect(x: 200, y: 200, width: 100, height: 40), role: "AXButton", title: "Save", clickable: true, cachedAtMs: 1000),
                GazeSnapTarget(frame: CGRect(x: 500, y: 200, width: 100, height: 40), role: "AXButton", title: "Cancel", clickable: true, cachedAtMs: 1000),
            ],
            atMs: 1000
        )
        #expect(probe.isCacheFresh(atMs: 1200) == true)
        let snapped = probe.snapCachedTarget(near: CGPoint(x: 245, y: 218), atMs: 1200)
        #expect(snapped?.title == "Save")

        // Stale > 500ms returns nil (never trusts stale cache)
        #expect(probe.snapCachedTarget(near: CGPoint(x: 245, y: 218), atMs: 1700) == nil)

        // Explicit invalidation clears cache immediately
        probe.replaceCache(targets: [GazeSnapTarget(frame: CGRect(x: 200, y: 200, width: 100, height: 40), role: "AXButton", title: "Save")], atMs: 2000)
        probe.invalidate(reason: "focus_change")
        #expect(probe.isCacheFresh(atMs: 2010) == false)
    }

    @Test("G6 Independent ON/OFF Eye Cursor toggle keeps gaze tracking alive when cursor is hidden and supports custom open-DATA skins + JSON-only calibration")
    @MainActor
    func independentEyeCursorToggleAndJsonCalibration() throws {
        let state = GazeCursorState()
        state.gazeEnabled = true
        state.showGazeCursor = false

        // Cursor pixels are OFF, yet gaze coordinates & 80ms pre-onset freeze stay live!
        let pt = state.ingestGazeSample(rawPoint: CGPoint(x: 410, y: 280), atMs: 1000, confidence: 0.95)
        #expect(pt != nil)
        #expect(state.livePoint != nil)
        #expect(state.shouldRenderCursorPixels == false)

        // Flipping showGazeCursor ON renders immediately with 0ms warm-up!
        state.showGazeCursor = true
        #expect(state.shouldRenderCursorPixels == true)

        // Open-DATA custom skin ID works without closed enums
        state.activeSkinID = "halo_ring"
        #expect(state.activeSkin.id == "halo_ring")
        state.activeSkinID = "custom_neon_crosshair"
        #expect(state.activeSkin.id == "custom_neon_crosshair")
    }

    /// Walks through all five dots with eyes that seem to point at `seen(dot)`.
    @MainActor
    private func calibrate(_ state: GazeCursorState, to file: URL, seen: (CGPoint) -> CGPoint?) -> GazeCalibrationReceipt?? {
        var result: GazeCalibrationReceipt??
        let timing = GazeCalibrationTiming.default
        state.startFivePointCalibration(calibrationFileURL: file, installEscapeMonitors: false, startTimer: false) { result = .some($0) }
        for (n, dot) in GazeCursorState.fivePointNormalizedTargets.enumerated() {
            let at = CGPoint(x: dot.x * 1600, y: dot.y * 1000)
            // Still travelling from the dot before: must not count.
            state.ingestGazeSample(rawPoint: CGPoint(x: -900, y: 4000), atMs: Double(n) * 3000)
            state.advanceCalibrationTick(dt: timing.settleGraceSeconds)
            for i in 0..<20 {
                guard let p = seen(at) else { continue }
                let jitter = CGFloat(i % 5 - 2) * 3
                state.ingestGazeSample(rawPoint: CGPoint(x: p.x + jitter, y: p.y - jitter), atMs: Double(n) * 3000 + 600 + Double(i) * 33)
            }
            state.advanceCalibrationTick(dt: timing.lockOnDwellSeconds)
            state.advanceCalibrationTick(dt: timing.confirmPulseSeconds)
        }
        return result
    }

    @MainActor
    @Test func calibrationMeasuresTheEyesAndCorrectsThem() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("gaze-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: file) }
        let state = GazeCursorState()
        state.lastCalibrationReceipt = nil
        state.screenBounds = CGRect(x: 0, y: 0, width: 1600, height: 1000)
        // Eyes that seem to move half as far as they do, tilted, and off to one side.
        let skewed: (CGPoint) -> CGPoint = { CGPoint(x: 0.5 * $0.x + 0.1 * $0.y + 700, y: 0.4 * $0.y - 0.05 * $0.x - 90) }

        let finished = try #require(calibrate(state, to: file, seen: skewed))
        let receipt = try #require(finished)
        #expect(receipt.meanErrorPx < 10)
        #expect(state.calibrationPhase == GazeCalibrationStage.completed)
        state.advanceCalibrationTick(dt: 5)
        let looked = CGPoint(x: 1200, y: 300)
        let at = try #require(state.ingestGazeSample(rawPoint: skewed(looked), atMs: 90_000))
        #expect(hypot(at.x - looked.x, at.y - looked.y) < 10)
        #expect(state.clickPoint == at)

        let again = GazeCursorState()
        again.loadSavedCalibrationReceipt(from: file)
        #expect(again.lastCalibrationReceipt == receipt)

        // The error is what it really is, not a fixed number.
        let uneven = calibrate(state, to: file) { CGPoint(x: skewed($0).x + ($0.x > 800 && $0.y > 500 ? 220 : 0), y: skewed($0).y) }
        let measured = try #require(uneven)
        let shaky = try #require(measured)
        #expect(shaky.meanErrorPx > GazeCalibrationReceipt.clickErrorLimitPx)
        #expect(state.clickPoint == nil)
    }

    @MainActor
    @Test func calibrationFailsWhenTheEyesAreNotSeenOrDoNotMove() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("gaze-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: file) }
        for eyes: (CGPoint) -> CGPoint? in [{ _ in nil }, { _ in CGPoint(x: 800, y: 500) }] {
            let state = GazeCursorState()
            state.lastCalibrationReceipt = nil
            state.screenBounds = CGRect(x: 0, y: 0, width: 1600, height: 1000)
            let result = try #require(calibrate(state, to: file, seen: eyes))
            #expect(result == nil)
            #expect(state.calibrationPhase == GazeCalibrationStage.failed)
            #expect(!FileManager.default.fileExists(atPath: file.path))
        }
        // What older versions saved without measuring anything is not a calibration.
        try Data(#"{"schema":"trillion.gaze-calibration.v1","calibrator_kind":"ridge_poly2_headpose","pattern":"5pt_quick","point_count":5,"mean_error_px":42,"mean_error_deg":1.35,"calibrated_at":"2026-12-21T00:00:00Z"}"#.utf8).write(to: file)
        let old = GazeCursorState()
        old.lastCalibrationReceipt = nil
        old.loadSavedCalibrationReceipt(from: file)
        #expect(old.lastCalibrationReceipt == nil)
    }

    @Test("Item #16 Guided 5-point calibration enforces settle grace (>=0.4s), lock-on dwell (>=1.4s), per-point confirmation, completion banner, and clean Esc cancel")
    @MainActor
    func fivePointSpotlightCalibrationTimingAndCancelReset() throws {
        let state = GazeCursorState()
        let timing = GazeCalibrationTiming.default
        #expect(timing.settleGraceSeconds >= 0.4)
        #expect(timing.lockOnDwellSeconds >= 1.4)
        #expect(timing.confirmPulseSeconds >= 0.3)
        #expect(timing.completeBannerSeconds >= 0.7)
        #expect(GazeCursorState.fivePointTargets.map(\.id) == ["center", "top_left", "top_right", "bottom_right", "bottom_left"])

        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("xdive-gaze-cal-paced-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: tmp) }

        var completedReceipt: GazeCalibrationReceipt?
        state.startFivePointCalibration(
            calibrationFileURL: tmp,
            timing: timing,
            installEscapeMonitors: false,
            startTimer: false
        ) { receipt in
            completedReceipt = receipt
        }

        state.screenBounds = CGRect(x: 0, y: 0, width: 1600, height: 1000)
        func look() {
            let dot = state.activeCalibrationTarget.normalizedPoint
            for i in 0..<6 { state.ingestGazeSample(rawPoint: CGPoint(x: dot.x * 1600, y: dot.y * 1000), atMs: Double(i)) }
        }

        // Starts at Point 0 in settle grace (progress stays 0 while settling!)
        #expect(state.calibrationActive == true)
        #expect(state.calibrationStepIndex == 0)
        #expect(state.calibrationPhase == GazeCalibrationStage.settling)
        #expect(state.calibrationStepProgress == 0.0)

        // Advance 0.35s (< 0.50s settle grace): MUST stay in settling at point 0
        state.advanceCalibrationTick(dt: 0.35)
        #expect(state.calibrationStepIndex == 0)
        #expect(state.calibrationPhase == GazeCalibrationStage.settling)
        #expect(state.calibrationStepProgress == 0.0)

        // Finish settle grace -> enters locking phase
        state.advanceCalibrationTick(dt: 0.15)
        #expect(state.calibrationPhase == GazeCalibrationStage.locking)
        #expect(state.calibrationStepIndex == 0)

        // Advance 0.80s (half of 1.60s lock-on): MUST still be locking at point 0 with ~0.5 progress
        state.advanceCalibrationTick(dt: 0.80)
        #expect(state.calibrationStepIndex == 0)
        #expect(state.calibrationPhase == GazeCalibrationStage.locking)
        look()
        #expect(state.calibrationStepProgress >= 0.45 && state.calibrationStepProgress <= 0.55)

        // Finish remaining 0.80s of lock-on -> enters per-point confirmation (green checkmark pulse)
        state.advanceCalibrationTick(dt: 0.80)
        #expect(state.calibrationStepIndex == 0)
        #expect(state.calibrationPhase == GazeCalibrationStage.confirmed)
        #expect(state.calibrationStepProgress == 1.0)
        #expect(state.calibrationCompletedPoints == 1)

        // Advance 0.20s (< 0.35s confirm pulse): MUST still show confirmation before advancing
        state.advanceCalibrationTick(dt: 0.20)
        #expect(state.calibrationStepIndex == 0)
        #expect(state.calibrationPhase == GazeCalibrationStage.confirmed)

        // Finish confirmation pulse -> glides to Point 1 in settling phase
        state.advanceCalibrationTick(dt: 0.15)
        #expect(state.calibrationStepIndex == 1)
        #expect(state.calibrationPhase == GazeCalibrationStage.settling)
        #expect(state.calibrationStepProgress == 0.0)

        // Walk remaining 4 points through settle -> lock-on -> confirm
        for expectedPoint in 1..<5 {
            #expect(state.calibrationStepIndex == expectedPoint)
            #expect(state.calibrationPhase == GazeCalibrationStage.settling)
            state.advanceCalibrationTick(dt: timing.settleGraceSeconds)
            #expect(state.calibrationPhase == GazeCalibrationStage.locking)
            look()
            state.advanceCalibrationTick(dt: timing.lockOnDwellSeconds)
            #expect(state.calibrationPhase == GazeCalibrationStage.confirmed)
            #expect(state.calibrationCompletedPoints == expectedPoint + 1)
            state.advanceCalibrationTick(dt: timing.confirmPulseSeconds)
        }

        // After point 5 confirmation -> shows 0.8s "Calibrated" banner & saves JSON receipt
        #expect(state.calibrationActive == true)
        #expect(state.calibrationPhase == GazeCalibrationStage.completed)
        #expect(completedReceipt?.pointCount == 5)
        #expect(FileManager.default.fileExists(atPath: tmp.path))

        // After banner duration -> cleanly resets to idle pass-through state
        state.advanceCalibrationTick(dt: timing.completeBannerSeconds)
        #expect(state.calibrationActive == false)
        #expect(state.calibrationPhase == GazeCalibrationStage.idle)
        #expect(state.calibrationStepIndex == 0)
        #expect(state.calibrationStepProgress == 0.0)

        // Mid-run cancelCalibration() cleanly resets all state without firing onComplete
        var cancelledCallbackFired = false
        state.startFivePointCalibration(
            calibrationFileURL: tmp,
            timing: timing,
            installEscapeMonitors: false,
            startTimer: false
        ) { _ in
            cancelledCallbackFired = true
        }
        state.advanceCalibrationTick(dt: timing.settleGraceSeconds + 0.5)
        #expect(state.calibrationActive == true)
        state.cancelCalibration()
        #expect(state.calibrationActive == false)
        #expect(state.calibrationPhase == GazeCalibrationStage.idle)
        #expect(state.calibrationStepIndex == 0)
        #expect(state.calibrationStepProgress == 0.0)
        #expect(state.calibrationCompletedPoints == 0)
        #expect(cancelledCallbackFired == false)
    }

    @Test("G5 Linked SharedCameraBus excludes OBS/Sony stream cameras by default DATA")
    func linkedSharedCameraBusExcludesObsAndSony() {
        let cams = [
            CameraDeviceDescriptor(uniqueID: "obs", localizedName: "OBS Virtual Camera", isExternal: true),
            CameraDeviceDescriptor(uniqueID: "sony", localizedName: "Sony A7 IV", modelID: "Cam Link 4K", isExternal: true),
            CameraDeviceDescriptor(uniqueID: "mac", localizedName: "MacBook Pro Camera", isBuiltIn: true),
        ]
        let chosen = CameraDeviceSelector.select(from: cams, config: .default)
        #expect(chosen?.uniqueID == "mac")
    }

    @Test("Spotlight calibration overlay renders inactive when off and cleanly across settling, locking, confirmed, completed")
    @MainActor
    func calibrationOverlayRendersCleanlyAcrossAllStages() throws {
        let state = GazeCursorState()
        let viewport = CGSize(width: 640, height: 360)

        func renderRGBA(_ view: GazeCalibrationOverlayLeaf) -> (bytes: [UInt8], width: Int, height: Int)? {
            let width = Int(viewport.width)
            let height = Int(viewport.height)
            let bytesPerRow = width * 4
            var bytes = [UInt8](repeating: 0, count: height * bytesPerRow)
            let renderer = ImageRenderer(content: view.frame(width: viewport.width, height: viewport.height))
            renderer.scale = 1.0
            renderer.proposedSize = ProposedViewSize(viewport)
            var drew = false
            bytes.withUnsafeMutableBytes { raw in
                guard let base = raw.baseAddress,
                      let ctx = CGContext(
                        data: base,
                        width: width,
                        height: height,
                        bitsPerComponent: 8,
                        bytesPerRow: bytesPerRow,
                        space: CGColorSpaceCreateDeviceRGB(),
                        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                      ) else { return }
                ctx.clear(CGRect(origin: .zero, size: viewport))
                renderer.render { _, draw in
                    draw(ctx)
                    drew = true
                }
            }
            return drew ? (bytes, width, height) : nil
        }

        func renderedNonZeroAlphaCount(_ view: GazeCalibrationOverlayLeaf) -> Int {
            guard let img = renderRGBA(view) else { return -1 }
            let bytesPerRow = img.width * 4
            var count = 0
            // Sample on a 4px grid for fast deterministic verification.
            for y in stride(from: 0, to: img.height, by: 4) {
                for x in stride(from: 0, to: img.width, by: 4) {
                    if img.bytes[y * bytesPerRow + x * 4 + 3] > 0 {
                        count += 1
                    }
                }
            }
            return count
        }

        // 1. Inactive state: ZERO dim layer rendered!
        #expect(state.calibrationActive == false)
        #expect(GazeCalibrationOverlayLeaf.isOverlayVisible(calibrationActive: false, phase: GazeCalibrationStage.idle) == false)
        #expect(GazeCalibrationOverlayLeaf.isOverlayVisible(calibrationActive: false, phase: GazeCalibrationStage.locking) == false)
        let inactivePixels = renderedNonZeroAlphaCount(GazeCalibrationOverlayLeaf(gaze: state, size: viewport))
        #expect(inactivePixels == 0)

        // 2. Top pill copy is crisp, minimal, and contains zero jargon.
        let pillCopy = GazeCalibrationOverlayLeaf.topPillText(stepIndex: 0, total: 5)
        #expect(pillCopy == "Follow the light · Point 1 of 5 · Press Esc to cancel")
        let lowerCopy = pillCopy.lowercased()
        #expect(!lowerCopy.contains("ridge"))
        #expect(!lowerCopy.contains("json"))
        #expect(!lowerCopy.contains("5s"))

        // 3. Settling stage renders full-screen spotlight veil + pulsing target.
        state.calibrationActive = true
        state.calibrationStepIndex = 0
        state.calibrationPhase = GazeCalibrationStage.settling
        state.calibrationPhaseElapsed = 0.25
        state.calibrationStepProgress = 0.0
        #expect(GazeCalibrationOverlayLeaf.isOverlayVisible(calibrationActive: true, phase: state.calibrationPhase) == true)
        #expect(GazeCalibrationOverlayLeaf.showsSpotlight(phase: state.calibrationPhase) == true)
        #expect(GazeCalibrationOverlayLeaf.ringProgress(phase: state.calibrationPhase, stepProgress: 0.4) == 0.0)
        #expect(GazeCalibrationOverlayLeaf.settlingHaloScale(elapsed: 0.0, reduceMotion: true) == 1.0)
        let settlingPixels = renderedNonZeroAlphaCount(GazeCalibrationOverlayLeaf(gaze: state, size: viewport))
        #expect(settlingPixels > 1000)

        // The shared light is on the point, as round as it is, and never on two at once.
        let point = GazeCalibrationOverlayLeaf.targetPoint(for: 0, in: viewport)
        let lit = try #require(GazeCalibrationOverlayLeaf.lit(phase: state.calibrationPhase, at: point, bannerOpacity: 0))
        #expect(lit.count == 1 && lit[0].frame.midX == point.x && lit[0].frame.midY == point.y && lit[0].corner == lit[0].frame.width / 2)

        // 4. Locking stage sweeps progress ring cleanly 0 -> 1.
        state.calibrationStepIndex = 1
        state.calibrationPhase = GazeCalibrationStage.locking
        state.calibrationStepProgress = 0.55
        state.calibrationPhaseElapsed = 0.88
        #expect(GazeCalibrationOverlayLeaf.showsSpotlight(phase: state.calibrationPhase) == true)
        #expect(abs(GazeCalibrationOverlayLeaf.ringProgress(phase: state.calibrationPhase, stepProgress: 0.55) - 0.55) < 1e-9)
        #expect(GazeCalibrationOverlayLeaf.targetPoint(for: 1, in: viewport) == CGPoint(x: 0.12 * viewport.width, y: 0.14 * viewport.height))
        let lockingPixels = renderedNonZeroAlphaCount(GazeCalibrationOverlayLeaf(gaze: state, size: viewport))
        #expect(lockingPixels > 1000)

        // 5. Confirmed stage shows full emerald checkmark ring + confirmation pulse.
        state.calibrationPhase = GazeCalibrationStage.confirmed
        state.calibrationStepProgress = 1.0
        state.calibrationPhaseElapsed = 0.175
        #expect(GazeCalibrationOverlayLeaf.showsSpotlight(phase: state.calibrationPhase) == true)
        #expect(GazeCalibrationOverlayLeaf.ringProgress(phase: state.calibrationPhase, stepProgress: 0.2) == 1.0)
        #expect(abs(GazeCalibrationOverlayLeaf.confirmPulseFraction(elapsed: 0.175, duration: 0.35) - 0.5) < 1e-9)
        let confirmedPixels = renderedNonZeroAlphaCount(GazeCalibrationOverlayLeaf(gaze: state, size: viewport))
        #expect(confirmedPixels > 1000)

        // 6. Completed stage hides spotlight target and renders centered "Calibrated" banner with clean fade-out.
        state.calibrationPhase = GazeCalibrationStage.completed
        state.calibrationPhaseElapsed = 0.1
        #expect(GazeCalibrationOverlayLeaf.showsSpotlight(phase: state.calibrationPhase) == false)
        #expect(GazeCalibrationOverlayLeaf.completionBannerOpacity(phase: state.calibrationPhase, elapsed: 0.1, duration: 0.80) == 1.0)
        #expect(GazeCalibrationOverlayLeaf.completionBannerOpacity(phase: state.calibrationPhase, elapsed: 0.70, duration: 0.80) < 1.0)
        #expect(GazeCalibrationOverlayLeaf.completionBannerOpacity(phase: state.calibrationPhase, elapsed: 0.80, duration: 0.80) == 0.0)
        #expect(GazeCalibrationOverlayLeaf.lit(phase: state.calibrationPhase, at: point, bannerOpacity: 1)?.isEmpty == true, "dark under the last words")
        #expect(GazeCalibrationOverlayLeaf.lit(phase: state.calibrationPhase, at: point, bannerOpacity: 0.9) == nil, "and day as they go")
        let completedPixels = renderedNonZeroAlphaCount(GazeCalibrationOverlayLeaf(gaze: state, size: viewport))
        #expect(completedPixels > 1000)

        // 7. Reset back to inactive -> ZERO pixels again.
        state.cancelCalibration()
        #expect(state.calibrationActive == false)
        #expect(renderedNonZeroAlphaCount(GazeCalibrationOverlayLeaf(gaze: state, size: viewport)) == 0)
    }
}
