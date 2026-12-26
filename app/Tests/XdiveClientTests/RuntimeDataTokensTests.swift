import AppKit
import Foundation
import SwiftUI
import Testing

@testable import XdiveClient

@Suite struct RuntimeDataTokensTests {
    @Test func themeLoadsCanonicalScreenLookDataFromBundleAtRuntime() throws {
        #expect(Theme.loadedFromBundle, "Theme must decode screen-look-palette.json from Bundle.module")
        #expect(Theme.colourLadderLoadedFromBundle, "Theme must decode colour-ladder.json from Bundle.module")
        #expect(Theme.oneLookRuleCount > 0, "Theme must decode one-look-rules.json from Bundle.module")

        #expect(Theme.colourLadder.neutral == "#808080")
        #expect(Theme.colourLadder.ladder == ["authored", "default", "neutral"])
        #expect(Theme.colourLadder.hexLengths == [3, 4, 6, 8])

        // Verify palette keys came from bundled screen-look-palette.json
        #expect(Theme.tokens.palette["canopy"]?.light == "#FF1D1D")
        #expect(Theme.tokens.palette["sky"]?.dark == "#6AA8FF")
        #expect(Theme.tokens.palette["popover_glass_backing"]?.dark == "#141416")
        #expect(Theme.tokens.radius?.popover == 24)
        #expect(Theme.tokens.space?.popoverPadding == 12)
        #expect(Theme.tokens.duration?.base == 0.24)
        #expect(Theme.tokens.motion?.snappy?.response == 0.28)

        // Verify transitions-ds semantic motion tokens loaded from screen-look-palette.json DATA
        #expect(Theme.Duration.hoverIn == 0.12)
        #expect(Theme.Duration.hoverOut == 0.20)
        #expect(Theme.Duration.press == 0.08)
        #expect(Theme.Duration.release == 0.15)
        #expect(Theme.Duration.overlayEnter == 0.25)
        #expect(Theme.Duration.overlayExit == 0.15)
        #expect(Theme.Duration.sheetEnter == 0.40)
        #expect(Theme.Duration.sheetExit == 0.25)
        #expect(Theme.Duration.tooltipEnter == 0.15)
        #expect(Theme.Duration.tooltipExit == 0.0)
        #expect(Theme.Duration.stagger == 0.04)
        #expect(Theme.Motion.smoothOutCurve == (0.22, 1.0, 0.36, 1.0))
        #expect(Theme.Motion.drawerCurve == (0.32, 0.72, 0.0, 1.0))
        #expect(Theme.Motion.pressScaleValue == 0.97)
        #expect(Theme.Motion.pressScaleIconValue == 0.95)
        #expect(Theme.Motion.surfacePreScaleDialog == 0.96)
        #expect(Theme.Motion.surfacePreScaleDropdown == 0.97)
        #expect(Theme.Motion.surfacePreScaleDropdownExit == 0.99)
        #expect(Theme.Motion.surfacePreScaleTooltip == 0.98)
    }

    @Test func themeDecodesCustomJSONPayloadAndAppliesColourLadderDegradation() throws {
        let customJSON = """
        {
          "palette": {
            "canopy": { "light": "#123456", "dark": "#ABCDEF", "light_alpha": 0.9, "dark_alpha": 0.8 },
            "broken_hex": { "light": "not-a-hex", "dark": "#12", "light_alpha": 1.0, "dark_alpha": 1.0 }
          },
          "radius": { "popover": 28, "button": 10 },
          "duration": { "fast": 0.22 }
        }
        """
        let decoded = try ThemeTokens.decode(from: Data(customJSON.utf8))
        let pair = Theme.resolvedHexPair(
            key: "canopy",
            in: decoded,
            fallbackLight: 0xFF1D1D,
            fallbackDark: 0xFF1D1D
        )
        #expect(pair.light == 0x123456)
        #expect(pair.dark == 0xABCDEF)
        #expect(decoded.radius?.popover == 28)
        #expect(decoded.duration?.fast == 0.22)

        // Malformed hex falls back cleanly via colour-ladder without throwing
        let degraded = Theme.resolvedHexPair(
            key: "broken_hex",
            in: decoded,
            fallbackLight: 0x2563EB,
            fallbackDark: 0x6AA8FF
        )
        #expect(degraded.light == 0x2563EB)
        #expect(degraded.dark == 0x6AA8FF)

        // When no default hex is given, colour-ladder degrades to neutral #808080
        #expect(Theme.parseHex("invalid", fallback: nil) == 0x808080)
        #expect(Theme.parseHex("#abc", fallback: nil) == 0xAABBCC)
    }

    @Test func livingSignalLoadsCanonicalSoundSignalDataFromBundleAtRuntime() throws {
        #expect(LivingSignalTokens.loadedFromBundle, "LivingSignalTokens must decode sound-signal-tokens.json from Bundle.module")
        #expect(LivingSignalTokens.spec.motion?.enterBezier == [0.16, 1.0, 0.3, 1.0])
        #expect(LivingSignalTokens.spec.motion?.exitBezier == [0.4, 0.0, 1.0, 1.0])
        #expect(LivingSignalTokens.spec.envelope?.attackMs == 30.0)
        #expect(LivingSignalTokens.spec.envelope?.releaseMs == 120.0)
        #expect(LivingSignalTokens.spec.ribbon?.defaultStrandCount == 20)
        #expect(LivingSignalTokens.spec.aurora?.currentCount == 6)
        #expect(LivingSignalTokens.spec.grain?.opacity == 0.06)

        // Canonical bands & sound looks from tool-registry
        #expect(LivingSignalTokens.soundBands.map(\.id) == ["low", "mid", "high"])
        #expect(LivingSignalTokens.soundLooks.contains(where: { $0.id == "thread" }))
        #expect(LivingSignalTokens.soundLooks.contains(where: { $0.id == "aurora" }))
        #expect(LivingSignalTokens.defaultLookID == "thread")

        // Prove custom JSON overrides decode cleanly
        let customJSON = """
        {
          "motion": { "enter_bezier": [0.2, 0.9, 0.4, 1.0], "enter_duration": 0.45 },
          "envelope": { "attack_ms": 22.5, "release_ms": 140.0 },
          "ribbon": { "default_strand_count": 16 }
        }
        """
        let custom = try LivingSignalTokenSpec.decode(from: Data(customJSON.utf8))
        let bezier = LivingSignalTokens.resolveBezier(custom.motion?.enterBezier, fallback: (0, 0, 1, 1))
        #expect(bezier == (0.2, 0.9, 0.4, 1.0))
        #expect(custom.motion?.enterDuration == 0.45)
        #expect(custom.envelope?.attackMs == 22.5)
        #expect(custom.ribbon?.defaultStrandCount == 16)
    }

    @Test func sharingPolicyRegistryLoadsCanonicalSurfacePoliciesAndGranularSchemaFromBundle() throws {
        let registry = SharingPolicyRegistry.shared
        #expect(registry.loadedFromBundle, "SharingPolicyRegistry must decode surface-policies.json and sharing-grants-schema.json from Bundle.module")
        // Only what the relay enforces and the capture can limit itself to.
        let compiled = SharingPolicyRegistry.compiledFallbackSchema
        for offered in [registry.capabilities, compiled.capabilities] {
            #expect(offered.map(\.id) == ["can_view_stream", "can_draw_own_layer", "can_control_host_input"])
            for level in ["view", "draw", "control"] {
                #expect(registry.wireACLMode(for: registry.capabilityIDs(forACLMode: level)) == level)
            }
        }
        #expect(registry.scopes.map(\.id) == ["entire_screen", "display", "window"])
        for scopes in [registry.scopes, compiled.scopes] {
            #expect(scopes.map(\.shortLabel) == ["Main screen", "Pick a screen", "One window"])
        }
        #expect(registry.endRules.first?.id == "never")
        #expect(registry.endRules.dropFirst().allSatisfy { ($0.ttlSeconds ?? 0) > 0 })
        #expect(registry.surfacePolicies?.aclModes?["draw"]?.canDrawOwnLayer == true)
        #expect(registry.surfacePolicies?.aclModes?["control"]?.requiresExplicitSessionApproval == true)

        #expect(registry.wireACLMode(for: ["can_view_stream"]) == "view")
        #expect(registry.wireACLMode(for: ["can_view_stream", "can_draw_own_layer"]) == "draw")
        #expect(registry.wireACLMode(for: ["can_view_stream", "can_control_host_input"]) == "control")
    }
}
