import AppKit
import SwiftUI
import Testing

@testable import XdiveClient

@Suite struct ProviderLogoTests {
    @Test func allOfficialProviderBrandsLoadRealBundledAssets() throws {
        let officialBrands = ProviderBrand.allCases.filter { $0 != .custom }
        #expect(officialBrands.count >= 19)

        for brand in officialBrands {
            for isDark in [true, false] {
                let stem = try #require(
                    brand.assetName(isDark: isDark),
                    "expected official asset name for \(brand.rawValue) (isDark=\(isDark))"
                )
                let url = try #require(
                    ProviderLogoAssets.url(forAsset: stem),
                    "expected bundled PNG resource for \(brand.rawValue) (\(stem).png)"
                )
                let data = try Data(contentsOf: url)
                #expect(data.count > 200, "bundled PNG for \(stem) should be a real image (>200 bytes)")
                // Verify real PNG magic header (\x89PNG\r\n\x1a\n)
                #expect(Array(data.prefix(4)) == [0x89, 0x50, 0x4E, 0x47], "\(stem).png must be a real PNG")

                let img = try #require(
                    ProviderLogoAssets.image(for: brand, isDark: isDark),
                    "expected NSImage to load for \(brand.rawValue) (isDark=\(isDark))"
                )
                #expect(img.size.width >= 64 && img.size.height >= 64, "logo \(stem) should be high-res (>=64px)")
            }
        }

        // Hermes pairs distinct dark and light official assets so it never disappears on dark or light glass.
        #expect(ProviderBrand.hermes.assetName(isDark: true) == "hermes-dark")
        #expect(ProviderBrand.hermes.assetName(isDark: false) == "hermes-light")

        // Unknown/custom user-typed providers cleanly fall back with no fixed brand asset.
        #expect(ProviderBrand.custom.assetName(isDark: true) == nil)
        #expect(ProviderLogoAssets.image(for: .custom, isDark: true) == nil)
    }

    @MainActor
    @Test func providerLogoViewRendersNonEmptyPixelsInDarkAndLightModes() throws {
        let sampled: [ProviderBrand] = [
            .openai, .anthropic, .gemini, .antigravity, .t3Code,
            .opencode, .hermes, .cursor, .ollama, .mlx,
        ]
        for brand in sampled {
            for scheme in [ColorScheme.dark, ColorScheme.light] {
                let view = ProviderLogoView(brand: brand, size: 24)
                    .environment(\.colorScheme, scheme)
                let renderer = ImageRenderer(content: view)
                renderer.scale = 2
                let cg = try #require(renderer.cgImage, "failed to render \(brand.rawValue) in \(scheme)")
                #expect(cg.width >= 48 && cg.height >= 48)
            }
        }
    }

    @MainActor
    @Test func providerCornerBadgeFillsCircleCrisplyAcrossProvidersAndSchemes() throws {
        #expect(ProviderCornerBadge.logoFillFraction >= 0.88 && ProviderCornerBadge.logoFillFraction <= 0.92)
        #expect(LivingActorAvatar.cornerBadgeSize(for: 20) >= 13)
        #expect(LivingActorAvatar.cornerBadgeSize(for: 22) >= 13)
        #expect(LivingActorAvatar.cornerBadgeSize(for: 40) == 18)

        let featured: [ProviderBrand] = [.anthropic, .openai, .gemini, .antigravity]
        for brand in featured {
            for scheme in [ColorScheme.dark, ColorScheme.light] {
                let badge = ProviderCornerBadge(brand: brand, badgeSize: 13)
                    .padding(4)
                    .environment(\.colorScheme, scheme)
                let renderer = ImageRenderer(content: badge)
                renderer.scale = 2
                let cg = try #require(renderer.cgImage, "failed to render corner badge \(brand.rawValue) in \(scheme)")
                #expect(cg.width >= 26 && cg.height >= 26)
            }
        }
    }

    @MainActor
    @Test func openDataDrivenProviderBrandHandlesUnseenProvidersWithoutClosedEnum() throws {
        // Any provider added to byo-providers.json (or future provider) resolves cleanly to an open ID,
        // never collapsed to .custom, with deterministic display name, monogram, and rendered badge pixels.
        let unseen: [(raw: String, expectedId: String, expectedMonogram: String)] = [
            ("mistral", "mistral", "MI"),
            ("together", "together", "TA"),
            ("fireworks", "fireworks", "FA"),
            ("xai", "xai", "XA"),
            ("holo4-local", "holo4-local", "HL"),
            ("hcompany-api", "hcompany-api", "HA"),
            ("Perplexity Labs", "perplexity-labs", "PL"),
        ]
        for item in unseen {
            let brand = try #require(ProviderBrand.resolve(item.raw))
            #expect(brand.rawValue == item.expectedId)
            #expect(brand != .custom)
            #expect(brand.monogram == item.expectedMonogram)
            #expect(brand.assetName(isDark: true) == nil)
            #expect(ProviderBrand.infer(actorId: "actor:any:1", explicitProvider: item.raw) == brand)

            for scheme in [ColorScheme.dark, ColorScheme.light] {
                let view = ProviderLogoView(provider: item.raw, size: 22)
                    .environment(\.colorScheme, scheme)
                let renderer = ImageRenderer(content: view)
                renderer.scale = 2
                let cg = try #require(renderer.cgImage, "failed rendering monogram badge for \(item.raw) in \(scheme)")
                #expect(cg.width >= 44 && cg.height >= 44)
            }
        }

        // Passive inference never fabricates a provider from an unrelated actor name.
        #expect(ProviderBrand.infer(actorId: "MysteryBot", actorName: "HelperBot", explicitProvider: nil) == nil)
        #expect(ProviderBrand.resolve("   ") == nil)
    }

    @Test func t3CodeHostHarnessNeverOverridesActualModelProvider() {
        #expect(ProviderBrand.t3Code.isHostHarness == true)
        #expect(ProviderBrand.gemini.isHostHarness == false)
        #expect(ProviderBrand.antigravity.isHostHarness == false)
        #expect(ProviderBrand.openai.isHostHarness == false)
        #expect(ProviderBrand.anthropic.isHostHarness == false)

        // T3 Code's internal `claudeAgent` driver normalizes to Anthropic/Claude.
        #expect(ProviderBrand.resolve("claudeAgent") == .anthropic)
        #expect(ProviderBrand.resolve("claude-agent") == .anthropic)

        // When explicit provider is only the T3 Code host harness, an actual model/provider in
        // actorId or actorName wins instead of showing a T3 icon.
        #expect(ProviderBrand.infer(actorId: "agy:conv-1", actorName: "Jennifer", explicitProvider: "t3-code") == .antigravity)
        #expect(ProviderBrand.infer(actorId: "present:mcp_1", actorName: "Gemini Worker", explicitProvider: "t3-code") == .gemini)
        #expect(ProviderBrand.infer(actorId: "actor:codex:42", actorName: "Alec", explicitProvider: "t3-code") == .openai)

        // Pure T3 thread with no known model/provider still falls back cleanly to T3 Code.
        #expect(ProviderBrand.infer(actorId: "t3:thread-42", actorName: "Design Polish", explicitProvider: "t3-code") == .t3Code)
    }
}
