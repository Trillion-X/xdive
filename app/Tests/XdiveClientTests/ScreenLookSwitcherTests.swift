import AppKit
import Foundation
import Testing

@testable import XdiveClient

@Suite(.serialized) struct ScreenLookSwitcherTests {
    @Test func catalogLoadsCanonicalPresetsFromBundleAtRuntime() {
        #expect(Theme.presetsLoadedFromBundle, "Theme must decode screen-look-presets.json from Bundle.module")
        #expect(Theme.presets.count >= 8)
        let ids = Set(Theme.presets.map(\.id))
        for required in ["trillion", "midnight", "dreamcut", "ocean", "forest", "sunset", "lavender", "slate"] {
            #expect(ids.contains(required), "Missing canonical Screen Look preset: \(required)")
        }
    }

    @Test func selectingPresetUpdatesActiveTokensAndWebThemePayloadLive() {
        let original = Theme.activeLookID
        defer { _ = Theme.selectLook(original, notify: false) }

        let ocean = Theme.selectLook("ocean", notify: false)
        #expect(ocean.id == "ocean")
        #expect(Theme.activeLookID == "ocean")

        let pair = Theme.resolvedHexPair(key: "canopy", fallbackLight: 0xFF1D1D, fallbackDark: 0xFF1D1D)
        #expect(pair.light == Theme.parseHex(ocean.swatchLight.accent))
        #expect(pair.dark == Theme.parseHex(ocean.swatchDark.accent))

        let darkWeb = Theme.webThemePayload(for: "ocean", isDark: true)
        #expect(darkWeb["mode"] as? String == "dark")
        #expect(darkWeb["preset_id"] as? String == "ocean")
        #expect(darkWeb["--accent-primary"] as? String == ocean.swatchDark.accent)
        #expect(darkWeb["--bg-primary"] as? String == ocean.swatchDark.background)

        let lightWeb = Theme.webThemePayload(for: "ocean", isDark: false)
        #expect(lightWeb["mode"] as? String == "light")
        #expect(lightWeb["--accent-primary"] as? String == ocean.swatchLight.accent)

        // Unknown preset degrades cleanly to default ("trillion") without crashing
        let fallback = Theme.selectLook("nonexistent-preset", notify: false)
        #expect(fallback.id == ScreenLookCatalog.defaultLookID)
    }

    @Test func dynamicButtonPrimaryTextAdaptsToPresetAccentContrast() {
        let original = Theme.activeLookID
        defer { _ = Theme.selectLook(original, notify: false) }

        _ = Theme.selectLook("midnight", notify: false)
        let pair = Theme.resolvedHexPair(key: "button_primary_text", fallbackLight: 0xFFFFFF, fallbackDark: 0xFFFFFF)
        // Midnight light button is #000000 -> #FFFFFF text; Midnight dark button is #FFFFFF -> #000000 text
        #expect(pair.light == 0xFFFFFF)
        #expect(pair.dark == 0x000000)
    }
}
