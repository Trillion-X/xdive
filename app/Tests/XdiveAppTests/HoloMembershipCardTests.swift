import AppKit
import Foundation
import Metal
import SwiftUI
import Testing
import XdiveClient
import XdiveCore
@testable import XdiveApp

private func makeIsolatedDefaults() -> (UserDefaults, String) {
    let suite = "ai.xdive.app.holo-card-tests.\(UUID().uuidString)"
    let store = UserDefaults(suiteName: suite)!
    store.removePersistentDomain(forName: suite)
    return (store, suite)
}

private func pngSignatureMatches(_ data: Data) -> Bool {
    let magic: [UInt8] = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]
    guard data.count >= magic.count else { return false }
    return Array(data.prefix(magic.count)) == magic
}

private func averageLuminance(of bitmap: NSBitmapImageRep) -> Double {
    let w = bitmap.pixelsWide
    let h = bitmap.pixelsHigh
    guard w > 0, h > 0 else { return 0 }
    let stepX = max(1, w / 24)
    let stepY = max(1, h / 16)
    var sum = 0.0
    var count = 0
    for y in stride(from: 0, to: h, by: stepY) {
        for x in stride(from: 0, to: w, by: stepX) {
            if let c = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) {
                sum += 0.2126 * Double(c.redComponent) + 0.7152 * Double(c.greenComponent) + 0.0722 * Double(c.blueComponent)
                count += 1
            }
        }
    }
    return count > 0 ? sum / Double(count) : 0
}

@Suite struct HoloMembershipCardTests {

    // MARK: - Collectible Badge Evaluation

    @Test func emptySignalsUnlockZeroBadges() {
        let unlocked = CollectibleBadgeEngine.evaluate(signals: MembershipMilestoneSignals())
        #expect(unlocked.isEmpty)
    }

    @Test func eachMilestoneDeterministicallyUnlocksItsExactBadge() {
        let firstVoice = CollectibleBadgeEngine.evaluate(
            signals: MembershipMilestoneSignals(hasSpokenCommand: true)
        )
        #expect(firstVoice == [.firstVoice])

        let zeroMouse = CollectibleBadgeEngine.evaluate(
            signals: MembershipMilestoneSignals(hasCompletedBackgroundAction: true)
        )
        #expect(zeroMouse == [.zeroMouseFlow])

        // 2 agents is below the 3+ threshold; 3 agents unlocks Multi-Agent Conductor
        let twoAgents = CollectibleBadgeEngine.evaluate(
            signals: MembershipMilestoneSignals(liveAgentCount: 2)
        )
        #expect(twoAgents.isEmpty)

        let threeAgents = CollectibleBadgeEngine.evaluate(
            signals: MembershipMilestoneSignals(liveAgentCount: 3)
        )
        #expect(threeAgents == [.multiAgentConductor])

        let voiceSig = CollectibleBadgeEngine.evaluate(
            signals: MembershipMilestoneSignals(hasVoiceSignature: true)
        )
        #expect(voiceSig == [.voiceSignature])

        let liveHost = CollectibleBadgeEngine.evaluate(
            signals: MembershipMilestoneSignals(hasHostedLiveSurface: true)
        )
        #expect(liveHost == [.liveSurfaceHost])
    }

    @Test func badgePersistenceMergesAndRetainsEarnedMilestones() {
        let (store, suite) = makeIsolatedDefaults()
        defer { store.removePersistentDomain(forName: suite) }

        let initial = CollectibleBadgeEngine.sync(
            signals: MembershipMilestoneSignals(hasSpokenCommand: true, liveAgentCount: 1),
            in: store
        )
        #expect(initial == [.firstVoice])

        // Later sync with empty signals must NOT erase already-earned milestones
        let retained = CollectibleBadgeEngine.sync(
            signals: MembershipMilestoneSignals(),
            in: store
        )
        #expect(retained == [.firstVoice])

        // Earning additional milestones unions cleanly
        let expanded = CollectibleBadgeEngine.sync(
            signals: MembershipMilestoneSignals(
                hasCompletedBackgroundAction: true,
                liveAgentCount: 4,
                hasVoiceSignature: true,
                hasHostedLiveSurface: true
            ),
            in: store
        )
        #expect(expanded == Set(CollectibleBadge.allCases))
        #expect(CollectibleBadgeEngine.loadUnlocked(from: store) == Set(CollectibleBadge.allCases))
    }

    @MainActor
    @Test func signalsExtractionReadsRealAppStateAndProfile() {
        let (store, suite) = makeIsolatedDefaults()
        defer { store.removePersistentDomain(forName: suite) }

        let state = AppState(store: store)
        state.keyIsSaved = { _ in true }
        state.tasks = []
        state.actors = []
        state.live = false
        state.listening = false
        state.answer = nil
        state.consent = Disclosure.Consent()

        let baseline = CollectibleBadgeEngine.signals(from: state, profile: nil)
        #expect(CollectibleBadgeEngine.evaluate(signals: baseline).isEmpty)

        // Add real completed background task with a spoken command + 3 live agents + voice-enrolled profile
        var task = TaskRecord(id: "t1", title: "Open docs", state: "done", started: Date(), ended: Date(), mode: "background")
        task.steps = [Step(id: "s1", line: "say \"open docs\"", text: "Heard \"open docs\"", status: .done)]
        state.tasks = [task]
        state.actors = [
            ActorSeen(id: "live:claude:1", name: "Claude", voice: nil, working_on: "Coding", speaking: false),
            ActorSeen(id: "live:codex:2", name: "Codex", voice: nil, working_on: "Testing", speaking: false),
            ActorSeen(id: "live:neon:3", name: "Neon", voice: nil, working_on: "Reviewing", speaking: false),
            ActorSeen(id: "actor:claude:hist-1", name: "Historical", voice: nil, working_on: nil, speaking: false),
        ]
        let profile = ProfileSetupController.previewSample().activeProfile

        let earned = CollectibleBadgeEngine.evaluate(
            signals: CollectibleBadgeEngine.signals(from: state, profile: profile)
        )
        #expect(earned.contains(.firstVoice))
        #expect(earned.contains(.zeroMouseFlow))
        #expect(earned.contains(.multiAgentConductor))
        #expect(earned.contains(.voiceSignature))
        #expect(!earned.contains(.liveSurfaceHost))
    }

    // MARK: - 3D Tilt Physics & Clamping

    @Test func tiltAnglesClampStrictlyToPlusMinusTwelveDegreesAndHonorReduceMotion() {
        let center = HoloTiltPhysics.tilt(for: CGPoint(x: 0.5, y: 0.5))
        #expect(abs(center.x) < 1e-9)
        #expect(abs(center.y) < 1e-9)

        let topLeft = HoloTiltPhysics.tilt(for: CGPoint(x: 0.0, y: 0.0))
        #expect(abs(topLeft.x - 12.0) < 1e-9)
        #expect(abs(topLeft.y - (-12.0)) < 1e-9)

        let bottomRight = HoloTiltPhysics.tilt(for: CGPoint(x: 1.0, y: 1.0))
        #expect(abs(bottomRight.x - (-12.0)) < 1e-9)
        #expect(abs(bottomRight.y - 12.0) < 1e-9)

        // Out-of-bounds coordinates clamp cleanly to ±12°
        let extremeA = HoloTiltPhysics.tilt(for: CGPoint(x: -5.0, y: 10.0))
        #expect(extremeA.x >= -12.0 && extremeA.x <= 12.0)
        #expect(extremeA.y >= -12.0 && extremeA.y <= 12.0)
        #expect(abs(extremeA.x - (-12.0)) < 1e-9)
        #expect(abs(extremeA.y - (-12.0)) < 1e-9)

        let extremeB = HoloTiltPhysics.tilt(for: CGPoint(x: 99.0, y: -42.0))
        #expect(abs(extremeB.x - 12.0) < 1e-9)
        #expect(abs(extremeB.y - 12.0) < 1e-9)

        // Reduce Motion zeroes tilt completely
        let reduced = HoloTiltPhysics.tilt(for: CGPoint(x: 1.0, y: 0.0), reduceMotion: true)
        #expect(reduced.x == 0.0 && reduced.y == 0.0)

        // Shadow offset matches HoloCard.jsx formula (-tiltY * 0.7, tiltX * 0.7)
        let shadow = HoloTiltPhysics.shadowOffset(tiltX: 10.0, tiltY: -8.0)
        #expect(abs(shadow.width - 5.6) < 1e-9)
        #expect(abs(shadow.height - 7.0) < 1e-9)
    }

    // MARK: - Deterministic Member Number Formatting

    @Test func memberNumberFormattingIsDeterministic() {
        #expect(HoloMembershipCardModel.formatMemberNumber(1) == "#0001")
        #expect(HoloMembershipCardModel.formatMemberNumber(7) == "#0007")
        #expect(HoloMembershipCardModel.formatMemberNumber(42) == "#0042")
        #expect(HoloMembershipCardModel.formatMemberNumber(9999) == "#9999")
        #expect(HoloMembershipCardModel.formatMemberNumber(12345) == "#12345")
        // Non-positive values normalize cleanly to #0001
        #expect(HoloMembershipCardModel.formatMemberNumber(0) == "#0001")
        #expect(HoloMembershipCardModel.formatMemberNumber(-17) == "#0001")

        let (store, suite) = makeIsolatedDefaults()
        defer { store.removePersistentDomain(forName: suite) }
        #expect(CollectibleBadgeEngine.memberNumber(in: store) == 1)
        store.set(27, forKey: CollectibleBadgeEngine.memberNumberKey)
        #expect(CollectibleBadgeEngine.memberNumber(in: store) == 27)
    }

    // MARK: - 3× Retina ImageRenderer PNG Export (Dark Obsidian & Light Pearl)

    @MainActor
    @Test func imageRendererExportsThreeXRetinaPNGInDarkAndLightThemes() throws {
        _ = NSApplication.shared
        let model = HoloMembershipCardModel.previewSample()

        let darkData = try #require(
            HoloMembershipCardExporter.renderPNGData(model: model, colorScheme: .dark),
            "Dark Obsidian Foil PNG export returned nil"
        )
        let lightData = try #require(
            HoloMembershipCardExporter.renderPNGData(model: model, colorScheme: .light),
            "Light Pearl Foil PNG export returned nil"
        )

        #expect(!darkData.isEmpty)
        #expect(!lightData.isEmpty)
        #expect(pngSignatureMatches(darkData))
        #expect(pngSignatureMatches(lightData))

        let darkBitmap = try #require(NSBitmapImageRep(data: darkData))
        let lightBitmap = try #require(NSBitmapImageRep(data: lightData))

        // 320×200pt @ 3× = 960×600px (verify width >= 900)
        #expect(darkBitmap.pixelsWide >= 900)
        #expect(darkBitmap.pixelsHigh >= 550)
        #expect(lightBitmap.pixelsWide >= 900)
        #expect(lightBitmap.pixelsHigh >= 550)

        // Verify Dark Obsidian Foil vs Light Pearl Foil actually render distinct tonal themes
        let darkLuma = averageLuminance(of: darkBitmap)
        let lightLuma = averageLuminance(of: lightBitmap)
        #expect(darkLuma < 0.35, "Expected Dark Obsidian Foil to have dark average luminance, got \(darkLuma)")
        #expect(lightLuma > 0.65, "Expected Light Pearl Foil to have bright pearl average luminance, got \(lightLuma)")
        #expect(lightLuma - darkLuma > 0.40)

        // Both lines should have dark ink on the pearl foil, even after export.
        for rows in [50..<130, 460..<560] {
            var ink = 0
            for y in rows {
                for x in 55..<250 {
                    if let c = lightBitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB), c.brightnessComponent < 0.42 { ink += 1 }
                }
            }
            #expect(ink > 400)
        }

        // Verify file export writes valid PNG bytes to disk
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("v80-15-export-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let savedURL = try #require(
            HoloMembershipCardExporter.saveToDesktop(model: model, colorScheme: .dark, directory: tempDir)
        )
        #expect(savedURL.lastPathComponent == "xdive-member.png")
        let diskBytes = try Data(contentsOf: savedURL)
        #expect(pngSignatureMatches(diskBytes))
        #expect(diskBytes.count > 10_000)
    }

    @MainActor
    @Test func membershipCardSheetRendersInDarkAndLightThemes() {
        _ = NSApplication.shared
        let model = HoloMembershipCardModel.previewSample()

        for scheme in [ColorScheme.dark, ColorScheme.light] {
            let appearance = NSAppearance(named: scheme == .dark ? .darkAqua : .aqua)
            let sheet = MembershipCardSheet(model: model, isStatic: true, showCloseButton: true)
                .environment(\.colorScheme, scheme)
                .environment(\.profileShotStatic, true)
            let renderer = ImageRenderer(content: sheet)
            renderer.scale = 2
            var image: CGImage?
            (appearance ?? NSAppearance.currentDrawing()).performAsCurrentDrawingAppearance {
                image = renderer.cgImage
            }
            #expect(image != nil, "MembershipCardSheet failed to render in \(scheme)")
            #expect((image?.width ?? 0) >= 700)
            #expect((image?.height ?? 0) >= 550)
            #expect((image?.height ?? 0) <= 640, "No empty row for feedback")
        }
    }

    // MARK: - Real Native Metal GPU Shader Compilation & Physical Light Reactivity

    @Test func threeRaisedCursorsHaveSeparateShoulders() throws {
        guard let device = HoloFoilMetalRenderer.shared.device else { return }
        let texture = try #require(HoloFoilMetalRenderer.makeEmbossTexture(
            device: device, pixelWidth: 960, pixelHeight: 600, renderScale: 3,
            memberName: "ethös member", memberNumber: ""
        ))
        var pixels = [UInt8](repeating: 0, count: 960 * 600 * 4)
        texture.getBytes(&pixels, bytesPerRow: 960 * 4, from: MTLRegionMake2D(0, 0, 960, 600), mipmapLevel: 0)

        // Cross all three cursors along the diagonal through the emblem's center.
        // Both the rounded height and the mask must drop into each groove.
        for channel in [1, 3] {
            var raised = false
            var edges: [Int] = []
            for x in 560..<880 {
                let y = 1035 - x
                let inside = pixels[(y * 960 + x) * 4 + channel] > 127
                if inside != raised { edges.append(x) }
                raised = inside
            }
            let expected = [624, 669, 683, 737, 750, 797]
            #expect(edges.count == expected.count)
            for (edge, target) in zip(edges, expected) {
                #expect(abs(edge - target) <= 2)
            }
        }
    }

    @Test func metalHoloFoilShaderLoadsAndCompilesOnGPU() throws {
        let source = try #require(
            HoloFoilMetalRenderer.loadMetalSource(),
            "HoloFoil.metal resource must load from Bundle.module"
        )
        #expect(source.contains("[[stitchable]] half4 holoFoil"))
        #expect(source.contains("kernel void holoFoilKernel"))
        #expect(source.contains("besselJ"))
        #expect(source.contains("rgbCmf"))
        #expect(source.contains("gamutMapLuma"))

        let renderer = HoloFoilMetalRenderer.shared
        if renderer.device != nil {
            #expect(
                renderer.isGPUCompiled,
                "Expected HoloFoil.metal to compile on Metal GPU (\(renderer.deviceName)); error: \(renderer.compileErrorDescription ?? "none")"
            )
            #expect(renderer.compiledFunctionNames.contains("holoFoil"))
            #expect(renderer.compiledFunctionNames.contains("holoFoilKernel"))

            let leftLight = try #require(
                renderer.renderCGImage(
                    pixelWidth: 320,
                    pixelHeight: 200,
                    light: CGPoint(x: 0.15, y: 0.20),
                    tiltX: 6.0,
                    tiltY: -8.0,
                    isDark: true,
                    awake: 0.9
                )
            )
            let rightLight = try #require(
                renderer.renderCGImage(
                    pixelWidth: 320,
                    pixelHeight: 200,
                    light: CGPoint(x: 0.85, y: 0.80),
                    tiltX: -6.0,
                    tiltY: 8.0,
                    isDark: true,
                    awake: 0.9
                )
            )

            let repA = NSBitmapImageRep(cgImage: leftLight)
            let repB = NSBitmapImageRep(cgImage: rightLight)
            var maxDelta = 0.0
            for y in stride(from: 20, to: 180, by: 20) {
                for x in stride(from: 20, to: 300, by: 20) {
                    if let ca = repA.colorAt(x: x, y: y)?.usingColorSpace(.sRGB),
                       let cb = repB.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) {
                        let d = abs(Double(ca.redComponent - cb.redComponent))
                            + abs(Double(ca.greenComponent - cb.greenComponent))
                            + abs(Double(ca.blueComponent - cb.blueComponent))
                        maxDelta = max(maxDelta, d)
                    }
                }
            }
            #expect(maxDelta > 0.10, "Expected GPU diffraction shader to react physically to tilt & light angle, got maxDelta=\(maxDelta)")
        }
    }
}
