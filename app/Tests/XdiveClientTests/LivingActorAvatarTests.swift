import AppKit
import CoreGraphics
import Foundation
import SwiftUI
import Testing

@testable import XdiveClient

@Suite struct LivingActorAvatarTests {
    /// macOS 15 crashes when the same picture was drawn in linear colours and in the usual ones and graphics memory is short.
    /// Only a face that is painted by hand may use linear colours, for its soft edges.
    @Test func aFaceThatIsAPictureIsDrawnInTheUsualColours() {
        #expect(LivingActorAvatar.colours(for: .imagePack) == .nonLinear)
        for painted in [AvatarStyleKind.illustratedCharacter, .globs, .generated, .vrm] { #expect(LivingActorAvatar.colours(for: painted) == .linear) }
    }

    @Test func fnv1a32MatchesPublishedTestVectorsAndUtf8Bytes() {
        #expect(LivingCharacterTraits.fnv1a32("") == 0x811C_9DC5)
        #expect(LivingCharacterTraits.fnv1a32("a") == 0xE40C_292C)
        #expect(LivingCharacterTraits.fnv1a32("foobar") == 0xBF9C_F968)
        #expect(LivingCharacterTraits.fnv1a32("é") != LivingCharacterTraits.fnv1a32("e"))
        #expect(LivingCharacterTraits.fnv1a32("Ada") == 0x9AC3_A55B)
        #expect(LivingCharacterTraits.fnv1a32("Theo") == 0x664F_3729)
        #expect(LivingCharacterTraits.fnv1a32("Mina") == 0xE969_8B22)
        #expect(LivingCharacterTraits.fnv1a32("Neon") == 0xC907_8B65)
    }

    @Test func traitsAreDeterministicAndDistinctAcrossAdaTheoMinaNeon() {
        let ada = LivingCharacterTraits.forActor("Ada")
        let adaAgain = LivingCharacterTraits.forActor("Ada")
        #expect(ada == adaAgain)
        #expect(LivingCharacterTraits.forActor("   ") == LivingCharacterTraits.forActor("xdive"))

        let theo = LivingCharacterTraits.forActor("Theo")
        let mina = LivingCharacterTraits.forActor("Mina")
        let neon = LivingCharacterTraits.forActor("Neon")

        // Exact cross-language parity with show-an-ai-as-a-living-face/read-data/agent-shapes.json
        #expect(ada.topper == .curls)
        #expect(ada.backdrop == .lavender)
        #expect(ada.eyewear == .round)

        #expect(theo.topper == .beanie)
        #expect(theo.backdrop == .sky)
        #expect(theo.eyewear == .none)

        #expect(mina.topper == .ears)
        #expect(mina.backdrop == .blush)
        #expect(mina.eyewear == .square)

        #expect(neon.topper == .bob)
        #expect(neon.backdrop == .apricot)
        #expect(neon.eyewear == .none)

        let toppers = Set([ada.topper, theo.topper, mina.topper, neon.topper])
        let backdrops = Set([ada.backdrop, theo.backdrop, mina.backdrop, neon.backdrop])
        let blinkIntervals = Set([ada.blink.intervalSec, theo.blink.intervalSec, mina.blink.intervalSec, neon.blink.intervalSec])
        #expect(toppers.count == 4)
        #expect(backdrops.count == 4)
        #expect(blinkIntervals.count == 4)
    }

    @Test func blinkCycleStaysWithinUnitBoundsAndMatchesPeriodicSchedule() {
        let ada = LivingCharacterTraits.forActor("Ada")
        let s = ada.blink
        #expect(s.intervalSec >= 2.8 && s.intervalSec <= 4.6)
        #expect(s.durationSec == 0.14)
        #expect(s.firstSec >= 0 && s.firstSec <= 2.4)

        // Open before first blink and mid-cycle
        #expect(LivingCharacterMotion.blinkWeight(at: max(0, s.firstSec - 0.1), schedule: s) == 0)
        #expect(LivingCharacterMotion.blinkWeight(at: s.firstSec + s.intervalSec * 0.5, schedule: s) == 0)

        // Peak close to 1.0 at half duration, both first and second cycles
        let peak1 = LivingCharacterMotion.blinkWeight(at: s.firstSec + s.durationSec * 0.5, schedule: s)
        let peak2 = LivingCharacterMotion.blinkWeight(at: s.firstSec + s.intervalSec + s.durationSec * 0.5, schedule: s)
        #expect(peak1 > 0.99 && peak1 <= 1.0)
        #expect(peak2 > 0.99 && peak2 <= 1.0)

        // Sweep across 10 seconds at 10ms steps: strictly within [0, 1]
        for step in 0...1000 {
            let t = Double(step) * 0.01
            let w = LivingCharacterMotion.blinkWeight(at: t, schedule: s)
            #expect(w >= 0.0 && w <= 1.0)
        }
        #expect(LivingCharacterMotion.blinkWeight(at: .nan, schedule: s) == 0)
        #expect(LivingCharacterMotion.blinkWeight(at: .infinity, schedule: s) == 0)
    }

    @Test func gazeClampingAndScreenDeltaStayWithinUnitSquare() {
        let extreme = LivingCharacterMotion.clampedGaze(x: 999, y: -420)
        #expect(extreme.x == 1.0 && extreme.y == -1.0)

        let nanGaze = LivingCharacterMotion.clampedGaze(x: .nan, y: .infinity)
        #expect(nanGaze == .zero)

        let rightDown = LivingCharacterMotion.gazeFromScreenDelta(dx: 180, dy: 120)
        #expect(rightDown.x > 0.5 && rightDown.x <= 1.0)
        #expect(rightDown.y > 0.4 && rightDown.y <= 1.0)

        let farLeftUp = LivingCharacterMotion.gazeFromScreenDelta(dx: -5000, dy: -5000)
        #expect(farLeftUp.x >= -1.0 && farLeftUp.x < -0.99)
        #expect(farLeftUp.y >= -1.0 && farLeftUp.y < -0.99)

        // Smoother follows continuously without jumping, and centers immediately on Reduce Motion
        let smoother = LivingGazeSmoother()
        let first = smoother.sample(target: CGPoint(x: 0, y: 0), now: 1.0, reduceMotion: false)
        #expect(first == .zero)
        let mid = smoother.sample(target: CGPoint(x: 1, y: -1), now: 1.016, reduceMotion: false)
        #expect(mid.x > 0.1 && mid.x < 0.5)
        #expect(mid.y < -0.1 && mid.y > -0.5)
        let reduced = smoother.sample(target: CGPoint(x: 1, y: 1), now: 1.032, reduceMotion: true)
        #expect(reduced == .zero)
    }

    @Test func lipSyncMouthApertureIsQuietAtRestAndModulatesWhenSpeaking() {
        let seed = LivingCharacterTraits.fnv1a32("Ada")
        #expect(LivingCharacterMotion.mouthAperture(speaking: false, speechLevel: 0.9, time: 1.0, seed: seed) == 0)

        var samples: [Double] = []
        for step in 0..<40 {
            let t = Double(step) * 0.04
            let a = LivingCharacterMotion.mouthAperture(speaking: true, speechLevel: 0.75, time: t, seed: seed)
            #expect(a >= 0.0 && a <= 1.0)
            samples.append(a)
        }
        let minVal = samples.min() ?? 0
        let maxVal = samples.max() ?? 0
        #expect(maxVal - minVal > 0.25, "speaking mouth aperture should animate across syllable cadence")

        let quietSpeech = LivingCharacterMotion.mouthAperture(speaking: true, speechLevel: 0.1, time: 0.25, seed: seed, reduceMotion: true)
        let loudSpeech = LivingCharacterMotion.mouthAperture(speaking: true, speechLevel: 0.95, time: 0.25, seed: seed, reduceMotion: true)
        #expect(loudSpeech > quietSpeech)
        #expect(loudSpeech <= 1.0)
    }

    @Test func providerBrandResolvesAllOfficialProviders() {
        #expect(ProviderBrand.resolve("OpenAI") == .openai)
        #expect(ProviderBrand.resolve("ChatGPT plan") == .openai)
        #expect(ProviderBrand.resolve("codex") == .openai)
        #expect(ProviderBrand.resolve("Anthropic") == .anthropic)
        #expect(ProviderBrand.resolve("claude-code") == .anthropic)
        #expect(ProviderBrand.resolve("Gemini") == .gemini)
        #expect(ProviderBrand.resolve("antigravity") == .antigravity)
        #expect(ProviderBrand.resolve("opencode") == .opencode)
        #expect(ProviderBrand.resolve("pi") == .pi)
        #expect(ProviderBrand.resolve("hermes") == .hermes)
        #expect(ProviderBrand.resolve("cursor") == .cursor)
        #expect(ProviderBrand.resolve("t3-code") == .t3Code)
        #expect(ProviderBrand.resolve("ollama") == .ollama)
        #expect(ProviderBrand.resolve("mlx") == .mlx)
        #expect(ProviderBrand.resolve("local") == .local)
        #expect(ProviderBrand.resolve("custom-mcp") == .custom)

        #expect(ProviderBrand.infer(actorId: "ai:claude:a", actorName: "Ada") == .anthropic)
        #expect(ProviderBrand.infer(actorId: "ai:openai:b", actorName: "Theo") == .openai)
        #expect(ProviderBrand.infer(actorId: "ai:gemini:c", actorName: "Mina") == .gemini)
        #expect(ProviderBrand.infer(actorId: "actor:opencode:1", actorName: "OpenCode in xdive") == .opencode)

    }

    @MainActor
    @Test func aLogoHasItsOwnSpaceBesideTheFace() throws {
        let claudeStack = ActorIdentityStack(actorId: "Claude Code", size: 22, status: .working, provider: "claude")
        #expect(claudeStack.resolvedBrand == .anthropic)
        #expect(abs(claudeStack.totalWidth - claudeStack.size * 1.92) < 0.001)

        let neonStack = ActorIdentityStack(actorId: "Neon", size: 26, status: .speaking, speechLevel: 0.6, provider: "antigravity")
        #expect(neonStack.resolvedBrand == .antigravity)
        #expect(abs(neonStack.totalWidth - neonStack.size * 1.92) < 0.001)

        let unknownStack = ActorIdentityStack(actorId: "MysteryBot", size: 22, status: .idle, provider: nil)
        #expect(unknownStack.resolvedBrand == nil)
        #expect(unknownStack.totalWidth == 22)

        let customStack = ActorIdentityStack(actorId: "LocalHook", size: 22, status: .working, provider: "custom")
        #expect(customStack.resolvedBrand == nil)
        #expect(customStack.totalWidth == 22)

        let specimens: [(String, String?, ActorAvatarStatus, CGFloat)] = [
            ("Neon", "antigravity", .speaking, 22),
            ("Ada", "claude", .needsYou, 26),
            ("Claude Code", "claude", .working, 22),
            ("Codex", "openai", .idle, 22),
            ("T3 Code", "t3-code", .working, 22),
        ]
        for (actorId, provider, status, size) in specimens {
            for scheme in [ColorScheme.light, ColorScheme.dark] {
                let view = ActorIdentityStack(actorId: actorId, size: size, status: status, speechLevel: 0.5, provider: provider)
                    .padding(4)
                    .environment(\.colorScheme, scheme)
                    .environment(\.livingAvatarStatic, true)
                let renderer = ImageRenderer(content: view)
                renderer.scale = 2
                let cg = try #require(renderer.cgImage, "failed to render ActorIdentityStack(\(actorId), \(status)) in \(scheme)")
                #expect(cg.width >= Int(size * 2) && cg.height >= Int(size * 2))
            }
        }
    }

    /// Compare the entire logo column with the maker's own image, including all its clear space.
    @MainActor @Test func logosKeepTheirOwnShape() async throws {
        for provider in ["qwen", "antigravity", "claude", "openai", "t3-code"] {
            for scheme in [ColorScheme.light, .dark] {
                // Start from the asset, so a disc added to ProviderLogoView itself also fails.
                let original: NSImage
                switch AppIcons.shared.source(of: provider) {
                case .logo(let brand):
                    original = try #require(ProviderLogoAssets.image(for: brand, isDark: scheme == .dark))
                case .app(let path):
                    _ = AppIcons.shared.picture(ofAppAt: path, size: 18)
                    await AppIcons.shared.settle()
                    original = try #require(AppIcons.shared.picture(ofAppAt: path, size: 18))
                case .symbol:
                    Issue.record("Missing logo for \(provider)")
                    continue
                }
                let mask = Image(nsImage: original).renderingMode(.template).resizable().interpolation(.high)
                    .scaledToFit().foregroundStyle(.black).frame(width: 18, height: 18)
                let bare = try AvatarCutOutTests.pixels(mask.frame(width: 28, height: 33), scheme)
                for status in ActorAvatarStatus.allCases {
                    let stack = ActorIdentityStack(actorId: "test", size: 25, status: status, harness: provider)
                    try #require(stack.badgeCount == 1)
                    let actual = try AvatarCutOutTests.pixels(stack.padding(4).environment(\.avatarStyleOverride, .illustratedCharacter), scheme)
                    // The stack is 25 + 5 + 18, padded by 4. In the rightmost 25pt the icon is centred at x = 43.
                    try #require(actual.count == 112 * 66 * 4 && bare.count == 56 * 66 * 4)
                    var different = 0, visible = 0
                    for y in 0..<66 {
                        for x in 0..<50 {
                            let i = (y * 112 + x + 62) * 4, j = (y * 56 + x + 4) * 4
                            let ink = actual[i] < 228 || actual[i+1] > 27 || actual[i+2] < 228
                            if ink && bare[j] > 250 { different += 1 }
                            if ink && bare[j] < 30 { visible += 1 }
                        }
                    }
                    #expect(different < 8 && visible > 10, "\(provider) \(scheme) \(status): \(different) pixels")
                }
            }
        }
    }

    @Test func globsTraitsEmotionsSilhouettesAndWcagContrastAreDeterministicAndValid() {
        // 12 canonical Kliourr emotions match show/globs/globs.js
        #expect(GlobEmotion.allCases.count == 12)
        for emotion in GlobEmotion.allCases {
            let eyes = GlobsGeometry.resolvedEyes(
                kind: .nimbus,
                pose: emotion.pose,
                look: CGPoint(x: 0.4, y: -0.2),
                blink: 0
            )
            #expect(!eyes.left.isEmpty, "left eye path empty for \(emotion)")
            #expect(!eyes.right.isEmpty, "right eye path empty for \(emotion)")
        }

        // All 16 Globs body silhouettes produce valid closed paths inside the 256x256 canonical tile
        #expect(GlobCharacterKind.allCases.count == 16)
        for kind in GlobCharacterKind.allCases {
            let body = GlobsGeometry.bodyPath(for: kind)
            let bounds = body.boundingRect
            #expect(!body.isEmpty, "body path empty for \(kind)")
            #expect(bounds.minX >= 10 && bounds.maxX <= 246, "body X out of 256 tile for \(kind): \(bounds)")
            #expect(bounds.minY >= 25 && bounds.maxY <= 235, "body Y out of 256 tile for \(kind): \(bounds)")
            #expect(GlobsGeometry.contrastRatio(GlobsGeometry.inkHex, kind.defaultHex) >= GlobsGeometry.minContrast)
        }

        // Dark color legibility guard lifts near-black colors to WCAG >= 3:1 against #0A0A0A ink
        let lifted = GlobsGeometry.legibleHex(0x111111)
        #expect(GlobsGeometry.contrastRatio(GlobsGeometry.inkHex, lifted) >= GlobsGeometry.minContrast)
        #expect(GlobsGeometry.legibleHex(0xFF6A1A) == 0xFF6A1A)

        // Deterministic FNV-1a actor mapping
        let neonA = GlobCharacterTraits.forActor("Neon")
        let neonB = GlobCharacterTraits.forActor("Neon")
        #expect(neonA == neonB)
        #expect(GlobCharacterTraits.forActor("   ") == GlobCharacterTraits.forActor("xdive"))
        let kinds = Set(["Neon", "Ada", "Theo", "Mina", "Claude Code", "Codex"].map { GlobCharacterTraits.forActor($0).kind })
        #expect(kinds.count >= 4)

        // Smoothstep blink squash bounds
        #expect(GlobsGeometry.blinkScaleY(for: 0.0) == 1.0)
        #expect(abs(GlobsGeometry.blinkScaleY(for: 1.0) - 0.12) < 1e-6)
        #expect(GlobsGeometry.blinkScaleY(for: .nan) == 1.0)
    }

    @Test func avatarStylePreferencePersistsAndSwitchesLivingActorAvatar() throws {
        let suite = "ai.xdive.tests.avatar-style.\(UUID().uuidString)"
        let isolated = try #require(UserDefaults(suiteName: suite))
        isolated.removePersistentDomain(forName: suite)
        defer { isolated.removePersistentDomain(forName: suite) }

        // Isolated store instance: no cross-test global state contention
        let store = AvatarStyleStore(defaults: isolated)
        #expect(store.style == nil)

        store.style = .globs
        #expect(AvatarStylePreference.load(from: isolated) == .globs)
        #expect(isolated.string(forKey: AvatarStylePreference.storageKey) == "globs")

        let reloaded = AvatarStyleStore(defaults: isolated)
        #expect(reloaded.style == .globs)

        reloaded.style = .notion
        #expect(AvatarStylePreference.load(from: isolated) == .notion)
        reloaded.style = nil
        #expect(AvatarStylePreference.load(from: isolated) == nil && AvatarStyleStore(defaults: isolated).style == nil)

        // Explicit overrides take precedence on LivingActorAvatar
        let avatarExplicitGlobs = LivingActorAvatar(actorId: "Neon", size: 22, styleOverride: .globs)
        #expect(avatarExplicitGlobs.effectiveStyle == .globs)

        let avatarExplicitNotion = LivingActorAvatar(actorId: "Neon", size: 22, styleOverride: .notion)
        #expect(avatarExplicitNotion.effectiveStyle == .notion)
    }

    @MainActor
    @Test func globsAvatarViewAndGlobsActorIdentityStackRenderInLightAndDark() throws {
        for scheme in [ColorScheme.light, ColorScheme.dark] {
            let standalone = GlobsAvatarView(
                actorId: "Nimbus",
                kindOverride: .nimbus,
                emotion: .happy,
                size: 48,
                speaking: true,
                speechLevel: 0.7,
                lookOverride: CGPoint(x: 0.35, y: -0.15),
                mouthOverride: 0.55
            )
            .environment(\.colorScheme, scheme)
            .environment(\.livingAvatarStatic, true)

            let standaloneRenderer = ImageRenderer(content: standalone)
            standaloneRenderer.scale = 2
            let standaloneCG = try #require(standaloneRenderer.cgImage)
            #expect(standaloneCG.width == 96 && standaloneCG.height == 96)

            let stack = ActorIdentityStack(
                actorId: "Neon",
                size: 26,
                status: .speaking,
                speechLevel: 0.65,
                provider: "antigravity",
                mouthOverride: 0.52
            )
            .padding(4)
            .environment(\.colorScheme, scheme)
            .environment(\.livingAvatarStatic, true)
            .environment(\.avatarStyleOverride, .globs)

            let stackRenderer = ImageRenderer(content: stack)
            stackRenderer.scale = 2
            let stackCG = try #require(stackRenderer.cgImage)
            #expect(stackCG.width >= 52 && stackCG.height >= 52)
        }
    }

    @MainActor
    @Test func qwenHasTheSameSpaceAndKeepsItsPurple() throws {
        // Explicit "qwen" and Qwen4 MLX model IDs must resolve the shared Qwen logo
        // with the exact same width as Claude/Antigravity/OpenAI.
        let qwenStack = ActorIdentityStack(actorId: "Coordinator", size: 22, status: .idle, provider: "qwen")
        #expect(qwenStack.resolvedBrand == ProviderBrand("qwen"))
        #expect(qwenStack.hasProviderBadge == true)
        #expect(abs(qwenStack.totalWidth - qwenStack.size * 1.92) < 0.001)

        let qwenModelStack = ActorIdentityStack(
            actorId: "Coordinator",
            size: 26,
            status: .speaking,
            speechLevel: 0.5,
            provider: "mlx-community/Qwen4-35B-A3B-4bit"
        )
        #expect(qwenModelStack.resolvedBrand == ProviderBrand("qwen"))
        #expect(qwenModelStack.hasProviderBadge == true)
        #expect(abs(qwenModelStack.totalWidth - qwenModelStack.size * 1.92) < 0.001)

        for scheme in [ColorScheme.light, ColorScheme.dark] {
            let view = ActorIdentityStack(actorId: "Coordinator", size: 22, status: .idle, provider: "qwen")
                .environment(\.colorScheme, scheme)
                .environment(\.livingAvatarStatic, true)
            let renderer = ImageRenderer(content: view)
            renderer.scale = 2
            let cg = try #require(renderer.cgImage, "failed to render Qwen ActorIdentityStack in \(scheme)")
            #expect(abs(CGFloat(cg.width) - qwenStack.totalWidth * 2) <= 1)
            #expect(cg.height >= 44)

            let rep = NSBitmapImageRep(cgImage: cg)
            var purplePixels = 0
            for y in 0..<cg.height {
                for x in (cg.width / 2)..<cg.width {
                    if let c = rep.colorAt(x: x, y: y)?.usingColorSpace(.sRGB),
                       c.alphaComponent > 0.7,
                       c.blueComponent > 0.72,
                       c.redComponent > 0.25,
                       c.redComponent < 0.62,
                       c.greenComponent < 0.55 {
                        purplePixels += 1
                    }
                }
            }
            #expect(purplePixels >= 12, "expected visible Qwen purple mark pixels beside the face (\(scheme)), found \(purplePixels)")
        }
    }

    /// It is asked how it looks 15 times a second, or 30 while it speaks. It is drawn when that is something else.
    @MainActor @Test(arguments: [false, true]) func aFaceIsDrawnAgainOnlyWhenItLooksDifferent(_ speaks: Bool) async throws {
        let probe = DrawProbe()
        let face = LivingActorAvatar(actorId: "Ada", size: 28, speaking: speaks, speechLevel: 0.6, lookOverride: .zero, blinkOverride: 0, styleOverride: .illustratedCharacter)
        let host = NSHostingView(rootView: face.environment(\.drawProbe, probe).environment(\._accessibilityReduceMotion, false))
        host.frame = NSRect(x: 0, y: 0, width: 28, height: 28)
        let window = NSWindow(contentRect: host.frame, styleMask: .borderless, backing: .buffered, defer: false)  // never shown
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.close() }
        /// How often it is drawn in that time, or `enough` as soon as it was. Beside other tests one picture can take a second.
        func drawn(_ enough: Int = .max, within seconds: Double) async throws -> Int {
            let before = probe.faces, end = CACurrentMediaTime() + seconds
            while CACurrentMediaTime() < end, probe.faces - before < enough {
                window.layoutIfNeeded()
                window.displayIfNeeded()
                try await Task.sleep(for: .milliseconds(20))
            }
            return probe.faces - before
        }
        #expect(try await drawn(1, within: 30) >= 1, "its first picture")
        if speaks {
            #expect(try await drawn(4, within: 30) >= 4)
            return
        }
        // Every face watches the one list of styles, and other tests change it meanwhile: each change is a new picture, rightly.
        // A face that drew itself on every tick would never have a whole second without one.
        var times = 0
        for _ in 0..<20 {
            times = try await drawn(within: 1)
            if times == 0 { break }
        }
        #expect(times == 0, "drawn \(times) times in its last second")
    }
}
