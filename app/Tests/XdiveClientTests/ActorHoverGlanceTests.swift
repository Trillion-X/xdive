import AppKit
import CoreGraphics
import Foundation
import SwiftUI
import ScreenLookMacChrome
import Testing
import XdiveCore
@testable import XdiveClient

@Suite struct ActorHoverGlanceTests {
    private static func makeTestThumbnail(width: Int = 320, height: Int = 200) throws -> CGImage {
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let ctx = try #require(CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        ctx.setFillColor(CGColor(srgbRed: 0.14, green: 0.22, blue: 0.34, alpha: 1.0))
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        ctx.setFillColor(CGColor(srgbRed: 0.96, green: 0.97, blue: 0.99, alpha: 1.0))
        ctx.fill(CGRect(x: 16, y: 24, width: width - 32, height: height - 48))
        return try #require(ctx.makeImage())
    }

    @Test func ambientRingSpecDifferentiatesIdleWorkingNeedsYouAndSpeakingAndHonorsReduceMotion() {
        // 1. Idle: calm hairline ring, strictly 0 Hz, zero halo.
        let idle = ActorAmbientRingSpec.sample(status: .idle, time: 1.25, speechLevel: 0.8, reduceMotion: false)
        #expect(idle.isAnimated == false)
        #expect(idle.frameInterval == 0)
        #expect(idle.innerStrokeWidth == 1.0)
        #expect(idle.pulseScale == 1.0)
        #expect(idle.haloOpacity == 0)
        #expect(idle.showsOrbitalSheen == false)
        #expect(idle.showsAmberPulse == false)
        #expect(idle.showsAudioEchoRing == false)

        // 2. Working: subtle smooth living pulse + rotating orbital activity sheen.
        let workStart = ActorAmbientRingSpec.sample(status: .working, time: 0.0, reduceMotion: false)
        let workHalf = ActorAmbientRingSpec.sample(
            status: .working,
            time: ActorAmbientRingSpec.workingOrbitPeriod * 0.5,
            reduceMotion: false
        )
        #expect(workStart.isAnimated == true)
        #expect(workStart.frameInterval > 0)
        #expect(workStart.showsOrbitalSheen == true)
        #expect(workStart.orbitalAngleDegrees < 1.0)
        #expect(abs(workHalf.orbitalAngleDegrees - 180.0) < 1.0)
        #expect(workHalf.pulseScale > workStart.pulseScale)
        #expect(workStart.haloOpacity > 0 && workHalf.haloOpacity > 0)

        let workReduced = ActorAmbientRingSpec.sample(status: .working, time: 1.0, reduceMotion: true)
        #expect(workReduced.isAnimated == false)
        #expect(workReduced.frameInterval == 0)
        #expect(workReduced.showsOrbitalSheen == true)

        // 3. NeedsYou: warm amber breathing pulse.
        let attnStart = ActorAmbientRingSpec.sample(status: .needsYou, time: 0.0, reduceMotion: false)
        let attnPeak = ActorAmbientRingSpec.sample(
            status: .needsYou,
            time: ActorAmbientRingSpec.needsYouBreathPeriod * 0.5,
            reduceMotion: false
        )
        #expect(attnStart.isAnimated == true)
        #expect(attnStart.showsAmberPulse == true)
        #expect(attnPeak.pulseScale > attnStart.pulseScale + 0.10)
        #expect(attnStart.haloOpacity > attnPeak.haloOpacity)

        let attnReduced = ActorAmbientRingSpec.sample(status: .needsYou, time: 0.9, reduceMotion: true)
        #expect(attnReduced.isAnimated == false)
        #expect(attnReduced.showsAmberPulse == true)

        // 4. Speaking: crisp audio-reactive ring driven by speechLevel (and resilient to NaN).
        let speakQuiet = ActorAmbientRingSpec.sample(status: .speaking, time: 0.0, speechLevel: 0.05, reduceMotion: false)
        let speakLoud = ActorAmbientRingSpec.sample(status: .speaking, time: 0.0, speechLevel: 0.95, reduceMotion: false)
        let speakNaN = ActorAmbientRingSpec.sample(status: .speaking, time: .nan, speechLevel: .infinity, reduceMotion: false)
        #expect(speakQuiet.isAnimated == true)
        #expect(speakQuiet.showsAudioEchoRing == true)
        #expect(speakLoud.innerStrokeWidth > speakQuiet.innerStrokeWidth)
        #expect(speakLoud.pulseScale > speakQuiet.pulseScale)
        #expect(speakLoud.haloOpacity > speakQuiet.haloOpacity)
        #expect(speakNaN.pulseScale.isFinite && speakNaN.haloOpacity.isFinite)

        let speakReduced = ActorAmbientRingSpec.sample(status: .speaking, time: 0.2, speechLevel: 0.9, reduceMotion: true)
        #expect(speakReduced.isAnimated == false)
        #expect(speakReduced.showsAudioEchoRing == true)
    }

    @Test func surfaceProvidersDataContractLoadsCanonicalFourProvidersAndDemandTiersFromDisk() throws {
        let discoveredURL = try #require(
            ActorSurfaceProviderRegistry.discoverToolDataURL(),
            "Expected tools/capture-the-screen/read-data/surface-providers.json to be discoverable from workspace"
        )
        let registry = ActorSurfaceProviderRegistry(fileURL: discoveredURL)
        #expect(registry.loadedFromDataFile == true)
        #expect(registry.document.actorSymmetry == true)
        #expect(registry.hoverDelayMs == 180)
        #expect(registry.hintText == "Click to focus · ⌘-click to multi-select")

        // All 4 uniform surface providers in priority order.
        #expect(registry.providers.map(\.id) == [
            "virtual_display",
            "desktop_independent_window",
            "webrtc_peer",
            "activity_canvas",
        ])

        // Demand-tiered FPS tiers: dormant 0 / glance 2 / live 60.
        let dormant = try #require(registry.demandTier(id: "dormant"))
        let glance = try #require(registry.demandTier(id: "glance"))
        let live = try #require(registry.demandTier(id: "live"))
        #expect(dormant.maxFPS == 0 && dormant.captureEnabled == false)
        #expect(glance.maxFPS == 2 && glance.captureEnabled == true && glance.maxEdgePx == 320)
        #expect(live.maxFPS == 60 && live.captureEnabled == true && live.zeroCopySurface == true)

        // Uniform provider fallback chain (zero human-vs-AI splits).
        #expect(registry.selectProvider(hasVirtualDisplay: true, hasWindow: true, isRemotePeer: false, screenRecordingGranted: true).id == "virtual_display")
        #expect(registry.selectProvider(hasVirtualDisplay: false, hasWindow: true, isRemotePeer: false, screenRecordingGranted: true).id == "desktop_independent_window")
        #expect(registry.selectProvider(hasVirtualDisplay: false, hasWindow: false, isRemotePeer: true, screenRecordingGranted: false).id == "webrtc_peer")
        #expect(registry.selectProvider(hasVirtualDisplay: true, hasWindow: true, isRemotePeer: false, screenRecordingGranted: false).id == "activity_canvas")
        #expect(registry.selectProvider(hasVirtualDisplay: false, hasWindow: false, isRemotePeer: false, screenRecordingGranted: true).id == "activity_canvas")

        // Prove open DATA extensibility: custom 5th provider & custom tier decode cleanly without enum breakage.
        let customJSON = """
        {
          "schema_version": "1.1.0",
          "actor_symmetry": true,
          "demand_tiers": {
            "dormant": { "id": "dormant", "max_fps": 0, "max_edge_px": 0, "capture_enabled": false },
            "ultra_120": { "id": "ultra_120", "max_fps": 120, "max_edge_px": 2560, "capture_enabled": true, "zero_copy_surface": true }
          },
          "providers": [
            {
              "id": "remote_ipad_companion",
              "label": "iPad Surface",
              "icon": "ipad",
              "priority": 1,
              "locality": "remote",
              "requires_screen_recording": false,
              "isolates_user_desktop": true,
              "supports_live_frames": true,
              "supports_input_routing": true,
              "platforms": ["ipados"],
              "backend_api": "share-anything.companion"
            }
          ]
        }
        """
        let decoded = try ActorSurfaceProvidersDocument.decode(from: Data(customJSON.utf8))
        let customRegistry = ActorSurfaceProviderRegistry(document: decoded)
        #expect(customRegistry.demandTier(id: "ultra_120")?.maxFPS == 120)
        #expect(customRegistry.provider(id: "remote_ipad_companion")?.label == "iPad Surface")
    }

    @Test func hoverGlanceProjectionHandlesCliSubagentsWaitingStatesAndLiveWindowThumbnails() {
        let registry = ActorSurfaceProviderRegistry.shared

        // 1. CLI subagent with no window thumbnail -> native Live Activity Projection (never blank).
        let cliSubagent = ActorSeen(
            id: "present:claude:subagent-4",
            name: "Claude Code in xdive",
            voice: "af_heart",
            working_on: "Running swift test for Phase S1 ambient rings",
            speaking: false,
            provider: "claude",
            on_call: true
        )
        let cliProj = ActorHoverGlanceProjection.make(
            for: cliSubagent,
            connectedNames: ["Claude Code in xdive"],
            needsAttention: false,
            hasLiveThumbnail: false,
            registry: registry
        )
        #expect(cliProj.spokenName == "xdive")
        #expect(cliProj.status == .working)
        #expect(cliProj.statusLabel == "Working")
        #expect(cliProj.surfaceProviderID == "activity_canvas")

        // 2. Actor waiting for user approval -> "Waiting for you".
        let waitingActor = ActorSeen(
            id: "present:mcp_neon",
            name: "Neon",
            voice: "am_michael",
            working_on: "Checking goxdive.com mobile hero in Dia",
            speaking: false,
            provider: "antigravity",
            on_call: true
        )
        let waitingProj = ActorHoverGlanceProjection.make(
            for: waitingActor,
            connectedNames: ["Neon"],
            needsAttention: true,
            hasLiveThumbnail: false,
            registry: registry
        )
        #expect(waitingProj.spokenName == "Neon")
        #expect(waitingProj.status == .needsYou)
        #expect(waitingProj.statusLabel == "Waiting for you")

        // 3. Actor on call with no working_on text -> "On the call" + graceful non-empty summary.
        let onCallQuiet = ActorSeen(
            id: "present:mcp_ada",
            name: "Ada",
            voice: "af_bella",
            working_on: "   ",
            speaking: false,
            provider: "openai",
            on_call: true
        )
        let onCallProj = ActorHoverGlanceProjection.make(
            for: onCallQuiet,
            connectedNames: ["Ada"],
            hasLiveThumbnail: false,
            registry: registry
        )
        #expect(onCallProj.statusLabel == "On the call")

        // 4. Actor with live window thumbnail -> desktop_independent_window + caption.
        let thumbProj = ActorHoverGlanceProjection.make(
            for: waitingActor,
            connectedNames: ["Neon"],
            needsAttention: false,
            windowAppName: "Dia",
            windowTitle: "goxdive.com — Live Demo",
            hasLiveThumbnail: true,
            registry: registry
        )
        #expect(thumbProj.hasLiveThumbnail == true)
        #expect(thumbProj.surfaceProviderID == "desktop_independent_window")
        #expect(thumbProj.windowCaption == "Dia · goxdive.com — Live Demo")

        // 5. Window matcher excludes xdive's own windows and tiny chrome windows, picks matching host window.
        let candidates: [ActorSurfaceWindowCandidate] = [
            ActorSurfaceWindowCandidate(windowID: 1, appName: "xdive", bundleIdentifier: "ai.xdive.app", title: "Neon · xdive", bounds: CGRect(x: 0, y: 0, width: 360, height: 300)),
            ActorSurfaceWindowCandidate(windowID: 2, appName: "Dia", bundleIdentifier: "company.thebrowser.dia", title: "tiny", bounds: CGRect(x: 0, y: 0, width: 80, height: 40)),
            ActorSurfaceWindowCandidate(windowID: 3, appName: "Dia", bundleIdentifier: "company.thebrowser.dia", title: "goxdive.com", bounds: CGRect(x: 100, y: 100, width: 1280, height: 800)),
            ActorSurfaceWindowCandidate(windowID: 4, appName: "Music", bundleIdentifier: "com.apple.Music", title: "Lo-Fi", bounds: CGRect(x: 0, y: 0, width: 900, height: 600)),
        ]
        let matched = ActorSurfaceWindowMatcher.bestMatch(for: waitingActor, in: candidates)
        #expect(matched?.windowID == 3)
    }

    @MainActor
    @Test func hoverGlanceControllerRespects180msDwellCancelsEarlyHoverAndStreamsOnDwell() async throws {
        let thumb = try Self.makeTestThumbnail()
        final class Counter: @unchecked Sendable {
            private let lock = NSLock()
            var calls = 0
            func inc() -> Int {
                lock.lock()
                defer { lock.unlock() }
                calls += 1
                return calls
            }
            var value: Int {
                lock.lock()
                defer { lock.unlock() }
                return calls
            }
        }
        let captureCalls = Counter()

        let controller = ActorHoverGlanceController(
            hoverDelayMs: 180,
            dismissGraceMs: 40,
            captureSnapshot: { actor, _ in
                _ = captureCalls.inc()
                return ActorGlanceSnapshot(
                    image: thumb,
                    appName: "Dia",
                    windowTitle: actor.working_on,
                    windowID: 42
                )
            }
        )

        let neon = ActorSeen(
            id: "present:mcp_neon",
            name: "Neon",
            voice: "am_michael",
            working_on: "Checking goxdive.com",
            speaking: false,
            provider: "antigravity",
            on_call: true
        )
        let ada = ActorSeen(
            id: "present:mcp_ada",
            name: "Ada",
            voice: "af_heart",
            working_on: "Running swift test",
            speaking: false,
            provider: "claude",
            on_call: true
        )

        // Brief hover (< 180ms) must NOT open card and must trigger 0 captures (dormant 0 Hz).
        controller.beginHover(
            actor: neon,
            anchorRect: CGRect(x: 500, y: 320, width: 80, height: 28),
            connectedNames: ["Neon"],
            openPanelWindow: false
        )
        try await Task.sleep(for: .milliseconds(50))
        #expect(controller.isPresented == false)
        controller.endHover(actorID: neon.id)
        try await Task.sleep(for: .milliseconds(180))
        #expect(controller.isPresented == false)
        #expect(captureCalls.value == 0, "transient pass-over under 180ms must incur zero frame capture cost")

        // On a busy Mac the news that the pointer left comes late: by then the card would lie over the one it went to.
        controller.beginHover(
            actor: neon,
            anchorRect: CGRect(x: 500, y: 320, width: 80, height: 28),
            connectedNames: ["Neon"],
            openPanelWindow: false,
            isStillThere: { false }
        )
        try await Task.sleep(for: .milliseconds(260))
        #expect(controller.isPresented == false)
        controller.endHover(actorID: neon.id)

        // A press on a face closes whatever was coming, as the list does it: no card lies over it a moment later.
        controller.beginHover(
            actor: neon,
            anchorRect: CGRect(x: 500, y: 320, width: 80, height: 28),
            connectedNames: ["Neon"],
            openPanelWindow: false
        )
        try await Task.sleep(for: .milliseconds(50))
        controller.dismissImmediately()
        try await Task.sleep(for: .milliseconds(260))
        #expect(controller.isPresented == false)

        // Sustained dwell (>= 180ms) opens hover glance and populates async off-main-thread thumbnail.
        controller.beginHover(
            actor: neon,
            anchorRect: CGRect(x: 500, y: 320, width: 80, height: 28),
            connectedNames: ["Neon"],
            openPanelWindow: false
        )
        for _ in 0..<40 where !controller.isPresented || controller.state.thumbnail == nil {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(controller.isPresented == true)
        #expect(controller.state.actor?.id == neon.id)
        #expect(controller.state.thumbnail != nil)
        #expect(controller.state.windowAppName == "Dia")
        #expect(captureCalls.value == 1)

        // Gliding straight to adjacent chip switches seamlessly without flashing closed.
        controller.beginHover(
            actor: ada,
            anchorRect: CGRect(x: 590, y: 320, width: 80, height: 28),
            connectedNames: ["Ada"],
            openPanelWindow: false
        )
        #expect(controller.isPresented == true)
        #expect(controller.state.actor?.id == ada.id)

        controller.dismissImmediately()
        #expect(controller.isPresented == false)
        #expect(controller.state.actor == nil)
        #expect(controller.state.thumbnail == nil)
    }

    @Test func hoverGlancePlacementClampsInsideScreenAndFlipsAboveNearBottomEdge() {
        let visible = CGRect(x: 0, y: 25, width: 1440, height: 875)
        let cardSize = CGSize(width: ActorHoverGlanceCard.maxWidth, height: 214)

        // Normal chip below menu-bar popover -> places cleanly below chip.
        let topAnchor = CGRect(x: 700, y: 360, width: 92, height: 28)
        let below = ActorHoverGlancePlacement.compute(
            cardSize: cardSize,
            anchorQuartzRect: topAnchor,
            visibleFrameQuartz: visible,
            mainDisplayHeight: 900
        )
        #expect(below.flippedAbove == false)
        #expect(below.cardFrameQuartz.minY >= topAnchor.maxY)
        #expect(below.cardFrameQuartz.maxY <= visible.maxY - ActorHoverGlancePlacement.screenEdgeMargin)

        // Chip near right edge -> clamps horizontally inside screen margin.
        let rightEdgeAnchor = CGRect(x: 1380, y: 360, width: 52, height: 28)
        let rightClamped = ActorHoverGlancePlacement.compute(
            cardSize: cardSize,
            anchorQuartzRect: rightEdgeAnchor,
            visibleFrameQuartz: visible,
            mainDisplayHeight: 900
        )
        #expect(rightClamped.cardFrameQuartz.maxX <= visible.maxX - ActorHoverGlancePlacement.screenEdgeMargin)

        // Chip near bottom edge -> flips cleanly above anchor.
        let bottomAnchor = CGRect(x: 680, y: 840, width: 92, height: 28)
        let flipped = ActorHoverGlancePlacement.compute(
            cardSize: cardSize,
            anchorQuartzRect: bottomAnchor,
            visibleFrameQuartz: visible,
            mainDisplayHeight: 900
        )
        #expect(flipped.flippedAbove == true)
        #expect(flipped.cardFrameQuartz.maxY <= bottomAnchor.minY)

        // The window takes every press inside it, so none of it lies over the chip: a press there picks the AI.
        #expect(below.panelFrameAppKit.maxY <= 900 - topAnchor.maxY)
        #expect(flipped.panelFrameAppKit.minY >= 900 - bottomAnchor.minY)

        // A taller card keeps the edge next to its chip: its top below the chip, its bottom above it.
        let taller = CGSize(width: cardSize.width, height: cardSize.height + 76)
        let grownDown = ActorHoverGlancePlacement.compute(cardSize: taller, anchorQuartzRect: topAnchor, visibleFrameQuartz: visible, mainDisplayHeight: 900)
        #expect(grownDown.panelFrameAppKit.maxY == below.panelFrameAppKit.maxY)
        #expect(grownDown.panelFrameAppKit.minY == below.panelFrameAppKit.minY - 76)

        let grownUp = ActorHoverGlancePlacement.compute(cardSize: taller, anchorQuartzRect: bottomAnchor, visibleFrameQuartz: visible, mainDisplayHeight: 900)
        #expect(grownUp.panelFrameAppKit.minY == flipped.panelFrameAppKit.minY)
        #expect(grownUp.panelFrameAppKit.maxY == flipped.panelFrameAppKit.maxY + 76)
    }

    @MainActor
    @Test func hoverGlanceCardAndAmbientIdentityStackRenderCleanlyInLightAndDarkModes() throws {
        let thumb = try Self.makeTestThumbnail()
        let actor = ActorSeen(
            id: "present:mcp_neon",
            name: "Neon",
            voice: "am_michael",
            working_on: "Verifying goxdive.com landing page hero",
            speaking: false,
            provider: "antigravity",
            on_call: true
        )

        #expect(ActorHoverGlanceCard.minWidth == 210)
        #expect(ActorHoverGlanceCard.maxWidth == 300)

        let compactActor = ActorSeen(
            id: "present:mcp_ada",
            name: "Ada",
            voice: "af_bella",
            working_on: nil,
            speaking: false,
            provider: "openai",
            on_call: true
        )

        for scheme in [ColorScheme.light, ColorScheme.dark] {
            let compactView = ActorHoverGlanceCard(
                actor: compactActor,
                connectedNames: ["Ada"],
                needsAttention: false
            )
            .environment(\.colorScheme, scheme)
            .environment(\.livingAvatarStatic, true)

            let compactRenderer = ImageRenderer(content: compactView)
            compactRenderer.scale = 2.0
            let compactImg = try #require(compactRenderer.cgImage)
            #expect(compactImg.width >= Int(ActorHoverGlanceCard.minWidth * 2))
            #expect(compactImg.width < Int(ActorHoverGlanceCard.maxWidth * 2))
            #expect(compactImg.height > 0)

            let projectionView = ActorHoverGlanceCard(
                actor: actor,
                connectedNames: ["Neon"],
                needsAttention: false
            )
            .environment(\.colorScheme, scheme)
            .environment(\.livingAvatarStatic, true)

            let projRenderer = ImageRenderer(content: projectionView)
            projRenderer.scale = 2.0
            let projImg = try #require(projRenderer.cgImage)
            #expect(projImg.width >= Int(ActorHoverGlanceCard.minWidth * 2))
            #expect(projImg.width <= Int(ActorHoverGlanceCard.maxWidth * 2) + 80)
            #expect(projImg.height > 0)

            let thumbView = ActorHoverGlanceCard(
                actor: actor,
                connectedNames: ["Neon"],
                thumbnail: thumb,
                windowAppName: "Dia",
                windowTitle: "goxdive.com"
            )
            .environment(\.colorScheme, scheme)
            .environment(\.livingAvatarStatic, true)

            let thumbRenderer = ImageRenderer(content: thumbView)
            thumbRenderer.scale = 2.0
            let thumbImg = try #require(thumbRenderer.cgImage)
            #expect(thumbImg.width >= Int(ActorHoverGlanceCard.maxWidth * 2))
            #expect(thumbImg.width > compactImg.width)
            #expect(thumbImg.height >= Int(ActorHoverGlanceCard.previewHeight * 2))
        }

        // Render AmbientActorIdentityStack across all 4 states cleanly.
        for status in ActorAvatarStatus.allCases {
            let stack = AmbientActorIdentityStack(
                actorId: "Neon",
                size: 22,
                status: status,
                speechLevel: status == .speaking ? 0.72 : 0,
                provider: "antigravity"
            )
            .environment(\.livingAvatarStatic, true)
            let renderer = ImageRenderer(content: stack)
            renderer.scale = 2.0
            let img = try #require(renderer.cgImage)
            #expect(img.width > 0 && img.height > 0)
        }
    }

    @MainActor
    @Test func screenLookTactileSliderGeometryMathAndRenderingWorkInLightAndDarkModes() throws {
        // The fill lies concentric in its track, in both sizes.
        let rows = MacLook.current.rows(SliderRows.self)
        for size in [rows.regular, rows.compact] {
            #expect(Theme.Radius.isConcentric(outer: size.trackCornerRadius, inner: size.fillCornerRadius, insetX: size.fillInset, insetY: size.fillInset))
        }

        // Click-to-seek and drag value computation across arbitrary ranges.
        let vStart = SliderMath.value(forLocationX: 0, inWidth: 160, range: 0...1, thumbWidth: 16)
        let vMid = SliderMath.value(forLocationX: 80, inWidth: 160, range: 0...1, thumbWidth: 16)
        let vEnd = SliderMath.value(forLocationX: 160, inWidth: 160, range: 0...1, thumbWidth: 16)
        #expect(abs(vStart - 0.0) < 0.001)
        #expect(abs(vMid - 0.5) < 0.01)
        #expect(abs(vEnd - 1.0) < 0.001)

        // Stepped snapping and clamping.
        let snapped = SliderMath.value(forLocationX: 110, inWidth: 160, range: 0...100, thumbWidth: 16, step: 10)
        #expect(snapped.truncatingRemainder(dividingBy: 10) == 0)
        #expect(SliderMath.clamped(1.03, in: 0...1) == 1 && SliderMath.clamped(-0.03, in: 0...1) == 0)

        // Render normal & compact ScreenLookTactileSlider in light & dark modes.
        for scheme in [ColorScheme.light, ColorScheme.dark] {
            for compact in [false, true] {
                let slider = ScreenLookTactileSlider(
                    value: .constant(0.65),
                    in: 0...1,
                    compact: compact,
                    accessibilityLabel: "Test volume"
                )
                .frame(width: 140)
                .environment(\.colorScheme, scheme)

                let renderer = ImageRenderer(content: slider)
                renderer.scale = 2.0
                let img = try #require(renderer.cgImage)
                #expect(img.width >= 200 && img.height >= 36)
            }
        }
    }

    @MainActor
    @Test func hoverCardPerAgentVoiceAndSfxMixerPersistsKeepsHoverOpenAndUsesPlainTooltips() throws {
        let suite = "ai.xdive.test.actor-audio.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defaults.removePersistentDomain(forName: suite)
        defer { defaults.removePersistentDomain(forName: suite) }

        // Tooltips clearly cover voice & sound effects — never voice-only "Mute Neon's voice".
        #expect(ActorAudioCopy.speakerTooltip(shortName: "Neon", isMuted: false) == "Neon's voice & sound effects")
        #expect(ActorAudioCopy.speakerTooltip(shortName: "Neon", isMuted: true) == "Unmute Neon's audio")

        let neon = ActorSeen(
            id: "present:mcp_neon",
            name: "Neon",
            voice: "am_michael",
            working_on: "Checking build",
            speaking: false,
            provider: "antigravity",
            on_call: true
        )

        let store = ActorAudioPreferencesStore(defaults: defaults)
        var capturedLevels: ActorAudioLevels?
        store.onActorAudioChanged = { _, levels in
            capturedLevels = levels
        }

        // Persist independent Voice vs SFX volumes & mutes per agent ID.
        let custom = ActorAudioLevels(voiceMuted: false, voiceVolume: 0.85, sfxMuted: true, sfxVolume: 0.40)
        store.setLevels(custom, for: neon.id, actor: neon)
        #expect(capturedLevels == custom)

        let reloaded = ActorAudioPreferencesStore(defaults: defaults)
        let loaded = reloaded.levels(for: neon.id)
        #expect(loaded.voiceMuted == false)
        #expect(abs(loaded.voiceVolume - 0.85) < 0.001)
        #expect(loaded.sfxMuted == true)
        #expect(abs(loaded.sfxVolume - 0.40) < 0.001)
        #expect(loaded.effectiveSfxGain == 0.0)
        #expect(abs(loaded.effectiveVoiceGain - 0.85) < 0.001)

        // Hover-exit watchdog lock: state.isInteracting MUST stay true while mixer open or slider dragging.
        let hoverState = ActorHoverGlanceState()
        #expect(hoverState.isInteracting == false)
        hoverState.audioMixerExpanded = true
        #expect(hoverState.isInteracting == true)
        hoverState.audioMixerExpanded = false
        hoverState.isDraggingAudioSlider = true
        #expect(hoverState.isInteracting == true)
        hoverState.reset()
        #expect(hoverState.audioMixerExpanded == false)
        #expect(hoverState.isDraggingAudioSlider == false)
        #expect(hoverState.isInteracting == false)

        // Render ActorHoverGlanceCard with expanded inline Voice + Sound Effects mixer in light & dark modes.
        for scheme in [ColorScheme.light, ColorScheme.dark] {
            let card = ActorHoverGlanceCard(
                actor: neon,
                connectedNames: ["Neon"],
                audioMixerExpanded: .constant(true),
                audioStore: reloaded,
                onToggleMute: { _ in }
            )
            .environment(\.colorScheme, scheme)
            .environment(\.livingAvatarStatic, true)

            let renderer = ImageRenderer(content: card)
            renderer.scale = 2.0
            let img = try #require(renderer.cgImage)
            #expect(img.width >= Int(ActorHoverGlanceCard.minWidth * 2))
            #expect(img.height >= 260)
        }
    }

    @Test func theCardSaysNothingTwice() {
        func doing(_ work: String?, _ title: String? = nil, picture: Bool = false) -> String? { ActorHoverGlanceCard.doing(work, title: title, hasPicture: picture) }
        #expect(doing("Running the tests", "Launch film") == "Running the tests")
        #expect(doing("launch film ", "Launch film") == nil, "its chat is called that")
        #expect(doing(nil, "Launch film") == "Resting" && doing("Standing by") == "Resting", "it asks nothing of you")
        #expect(doing(" ", picture: true) == nil, "you see it")
        #expect(ActorHoverGlanceCard.doing("Standing by", title: nil, hasPicture: false, isAtWork: true) == nil, "its cursor says what it does")
    }

    @Test("ActorHoverGlanceCard expanded message composer renders borderless multi-line + voice tray in light & dark modes")
    @MainActor
    func hoverCardExpandedMessageComposerRendersInLightAndDark() throws {
        let steps = ActorSeen(
            id: "agy:42050316-33cf-48b2-8524-07effef1f059",
            name: "Steps",
            voice: "record:voice:lewis",
            working_on: "xDive Launch Film Production",
            speaking: false,
            provider: "antigravity",
            harnessKind: "turn",
            sessionTitle: "xDive Launch Film Production",
            idleSeconds: 120
        )
        let proofDir = ProcessInfo.processInfo.environment["XDIVE_HOVER_PROOF_DIR"]
        for (label, scheme) in [("light", ColorScheme.light), ("dark", ColorScheme.dark)] {
            let card = ActorHoverGlanceCard(
                actor: steps,
                connectedNames: ["Steps"],
                messageExpanded: .constant(true),
                onOpenIn: { _, _ in },
                onSendMessage: { _, _ in true },
                onToggleMute: { _ in },
                onLeave: { _ in },
                onViewSurface: { _ in }
            )
            .environment(\.colorScheme, scheme)
            .environment(\.livingAvatarStatic, true)
            .padding(20)
            .background(scheme == .dark ? Color(red: 0.08, green: 0.08, blue: 0.09) : Color(red: 0.94, green: 0.93, blue: 0.91))

            let renderer = ImageRenderer(content: card)
            renderer.scale = 2.0
            let img = try #require(renderer.cgImage)
            #expect(img.width >= Int(ActorHoverGlanceCard.maxWidth * 2))
            #expect(img.height >= 360)
            if let proofDir, !proofDir.isEmpty {
                let dirURL = URL(fileURLWithPath: proofDir, isDirectory: true)
                try FileManager.default.createDirectory(at: dirURL, withIntermediateDirectories: true)
                let rep = NSBitmapImageRep(cgImage: img)
                if let data = rep.representation(using: NSBitmapImageRep.FileType.png, properties: [:]) {
                    try data.write(to: dirURL.appendingPathComponent("hover-composer-\(label).png"))
                }
            }
        }
    }
}
