import AppKit
import Foundation
import SwiftUI

/// Adaptive light/dark colour row decoded from bundled `screen-look-palette.json`.
public struct ThemeColorToken: Codable, Equatable, Sendable {
    public let light: String
    public let dark: String
    public let lightAlpha: Double
    public let darkAlpha: Double

    enum CodingKeys: String, CodingKey {
        case light
        case dark
        case lightAlpha = "light_alpha"
        case darkAlpha = "dark_alpha"
    }

    public init(light: String, dark: String, lightAlpha: Double = 1.0, darkAlpha: Double = 1.0) {
        self.light = light
        self.dark = dark
        self.lightAlpha = lightAlpha
        self.darkAlpha = darkAlpha
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        light = try c.decode(String.self, forKey: .light)
        dark = try c.decode(String.self, forKey: .dark)
        lightAlpha = try c.decodeIfPresent(Double.self, forKey: .lightAlpha) ?? 1.0
        darkAlpha = try c.decodeIfPresent(Double.self, forKey: .darkAlpha) ?? 1.0
    }
}

/// Colour degradation contract decoded from canonical `colour-ladder.json`
/// (`Trillion-X/tool-registry/tools/screen-look/colour-ladder.json`).
public struct ColourLadderSpec: Codable, Equatable, Sendable {
    public let ladder: [String]
    public let neutral: String
    public let hexLengths: [Int]

    enum CodingKeys: String, CodingKey {
        case ladder
        case neutral
        case hexLengths = "hex_lengths"
    }

    public static let compiledDefault = ColourLadderSpec(
        ladder: ["authored", "default", "neutral"],
        neutral: "#808080",
        hexLengths: [3, 4, 6, 8]
    )

    public init(ladder: [String], neutral: String, hexLengths: [Int]) {
        self.ladder = ladder
        self.neutral = neutral
        self.hexLengths = hexLengths
    }
}

/// Spring response & damping pair decoded from bundled `screen-look-palette.json`.
public struct ThemeSpringToken: Codable, Equatable, Sendable {
    public let response: Double
    public let dampingFraction: Double

    enum CodingKeys: String, CodingKey {
        case response
        case dampingFraction = "damping_fraction"
    }

    public init(response: Double, dampingFraction: Double) {
        self.response = response
        self.dampingFraction = dampingFraction
    }
}

/// Runtime visual token bundle decoded from `Resources/Tokens/screen-look-palette.json`
/// (derived from `Trillion-X/tool-registry/tools/screen-look`).
public struct ThemeTokens: Codable, Equatable, Sendable {
    public struct RadiusSpec: Codable, Equatable, Sendable {
        public let popover: Double?
        public let bubble: Double?
        public let window: Double?
        public let button: Double?
        public let chip: Double?
        public let keycap: Double?
    }

    public struct SpaceSpec: Codable, Equatable, Sendable {
        public let s4: Double?
        public let s6: Double?
        public let s8: Double?
        public let s12: Double?
        public let s16: Double?
        public let s20: Double?
        public let s24: Double?
        public let s32: Double?
        public let popoverPadding: Double?

        enum CodingKeys: String, CodingKey {
            case s4, s6, s8, s12, s16, s20, s24, s32
            case popoverPadding = "popover_padding"
        }
    }

    public struct DurationSpec: Codable, Equatable, Sendable {
        public let micro: Double?
        public let fast: Double?
        public let base: Double?
        public let slow: Double?
        public let hoverIn: Double?
        public let hoverOut: Double?
        public let press: Double?
        public let release: Double?
        public let overlayEnter: Double?
        public let overlayExit: Double?
        public let sheetEnter: Double?
        public let sheetExit: Double?
        public let toastEnter: Double?
        public let toastExit: Double?
        public let tooltipEnter: Double?
        public let tooltipExit: Double?
        public let stagger: Double?

        enum CodingKeys: String, CodingKey {
            case micro, fast, base, slow
            case hoverIn = "hover_in"
            case hoverOut = "hover_out"
            case press, release
            case overlayEnter = "overlay_enter"
            case overlayExit = "overlay_exit"
            case sheetEnter = "sheet_enter"
            case sheetExit = "sheet_exit"
            case toastEnter = "toast_enter"
            case toastExit = "toast_exit"
            case tooltipEnter = "tooltip_enter"
            case tooltipExit = "tooltip_exit"
            case stagger
        }
    }

    public struct MotionSpec: Codable, Equatable, Sendable {
        public let reducedDuration: Double?
        public let snappy: ThemeSpringToken?
        public let buddy: ThemeSpringToken?
        public let soft: ThemeSpringToken?
        public let pop: ThemeSpringToken?
        public let smoothOutCurve: [Double]?
        public let drawerCurve: [Double]?
        public let pressScale: Double?
        public let pressScaleIcon: Double?
        public let surfacePreScaleDialog: Double?
        public let surfacePreScaleDropdown: Double?
        public let surfacePreScaleDropdownExit: Double?
        public let surfacePreScaleTooltip: Double?

        enum CodingKeys: String, CodingKey {
            case reducedDuration = "reduced_duration"
            case snappy, buddy, soft, pop
            case smoothOutCurve = "smooth_out_curve"
            case drawerCurve = "drawer_curve"
            case pressScale = "press_scale"
            case pressScaleIcon = "press_scale_icon"
            case surfacePreScaleDialog = "surface_pre_scale_dialog"
            case surfacePreScaleDropdown = "surface_pre_scale_dropdown"
            case surfacePreScaleDropdownExit = "surface_pre_scale_dropdown_exit"
            case surfacePreScaleTooltip = "surface_pre_scale_tooltip"
        }
    }

    public let palette: [String: ThemeColorToken]
    public let radius: RadiusSpec?
    public let space: SpaceSpec?
    public let duration: DurationSpec?
    public let motion: MotionSpec?

    public static let empty = ThemeTokens(palette: [:], radius: nil, space: nil, duration: nil, motion: nil)

    public init(
        palette: [String: ThemeColorToken],
        radius: RadiusSpec? = nil,
        space: SpaceSpec? = nil,
        duration: DurationSpec? = nil,
        motion: MotionSpec? = nil
    ) {
        self.palette = palette
        self.radius = radius
        self.space = space
        self.duration = duration
        self.motion = motion
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        palette = try c.decodeIfPresent([String: ThemeColorToken].self, forKey: .palette) ?? [:]
        radius = try c.decodeIfPresent(RadiusSpec.self, forKey: .radius)
        space = try c.decodeIfPresent(SpaceSpec.self, forKey: .space)
        duration = try c.decodeIfPresent(DurationSpec.self, forKey: .duration)
        motion = try c.decodeIfPresent(MotionSpec.self, forKey: .motion)
    }

    public static func decode(from data: Data) throws -> ThemeTokens {
        try JSONDecoder().decode(ThemeTokens.self, from: data)
    }

    /// Loads bundled JSON resource data by name from `Tokens/` (or bundle root).
    public static func loadBundledJSON(named name: String, from bundle: Bundle? = nil) -> Data? {
        let bundles: [Bundle] = bundle.map { [$0] } ?? ProviderLogoAssets.candidateBundles
        for resolved in bundles {
            let candidates: [URL?] = [
                resolved.url(forResource: name, withExtension: "json", subdirectory: "Tokens"),
                resolved.url(forResource: name, withExtension: "json"),
            ]
            for url in candidates.compactMap({ $0 }) {
                if let data = try? Data(contentsOf: url) {
                    return data
                }
            }
        }
        return nil
    }

    public static func load(from bundle: Bundle? = nil) -> (tokens: ThemeTokens, loadedFromBundle: Bool) {
        guard let data = loadBundledJSON(named: "screen-look-palette", from: bundle),
              let decoded = try? decode(from: data) else {
            return (.empty, false)
        }
        return (decoded, true)
    }
}

/// Preview swatch colours for a single light/dark variant of a canonical Screen Look preset.
public struct ScreenLookSwatch: Codable, Equatable, Sendable {
    public let background: String
    public let surface: String
    public let accent: String
    public let ink: String

    public init(background: String, surface: String, accent: String, ink: String) {
        self.background = background
        self.surface = surface
        self.accent = accent
        self.ink = ink
    }
}

/// A canonical Screen Look preset decoded from bundled `screen-look-presets.json`
/// (compiled directly from `Trillion-X/tool-registry/tools/screen-look/things-to-store-and-run.json`
/// via `resolve-screen-look-palette.js` — zero inline hardcoded look tables in Swift).
public struct ScreenLookPreset: Codable, Equatable, Identifiable, Sendable {
    public let id: String
    public let name: String
    public let subtitle: String
    public let sourceLightID: String
    public let sourceDarkID: String
    public let swatchLight: ScreenLookSwatch
    public let swatchDark: ScreenLookSwatch
    public let palette: [String: ThemeColorToken]
    public let webLight: [String: String]
    public let webDark: [String: String]

    enum CodingKeys: String, CodingKey {
        case id, name, subtitle, palette
        case sourceLightID = "source_light_id"
        case sourceDarkID = "source_dark_id"
        case swatchLight = "swatch_light"
        case swatchDark = "swatch_dark"
        case webLight = "web_light"
        case webDark = "web_dark"
    }

    public init(
        id: String,
        name: String,
        subtitle: String,
        sourceLightID: String,
        sourceDarkID: String,
        swatchLight: ScreenLookSwatch,
        swatchDark: ScreenLookSwatch,
        palette: [String: ThemeColorToken],
        webLight: [String: String] = [:],
        webDark: [String: String] = [:]
    ) {
        self.id = id
        self.name = name
        self.subtitle = subtitle
        self.sourceLightID = sourceLightID
        self.sourceDarkID = sourceDarkID
        self.swatchLight = swatchLight
        self.swatchDark = swatchDark
        self.palette = palette
        self.webLight = webLight
        self.webDark = webDark
    }

    public func swatch(isDark: Bool) -> ScreenLookSwatch {
        isDark ? swatchDark : swatchLight
    }

    public func themeTokens(inheriting base: ThemeTokens) -> ThemeTokens {
        ThemeTokens(
            palette: palette,
            radius: base.radius,
            space: base.space,
            duration: base.duration,
            motion: base.motion
        )
    }

    /// Concrete payload consumed directly by `overlay-look-tokens.js` (`window.xdiveLayerBridge?.setTheme(...)`
    /// so every embedded WKWebView switches in lockstep.
    public func webThemePayload(isDark: Bool) -> [String: Any] {
        let swatch = swatch(isDark: isDark)
        let vars = isDark ? webDark : webLight
        var payload: [String: Any] = [
            "id": isDark ? sourceDarkID : sourceLightID,
            "preset_id": id,
            "mode": isDark ? "dark" : "light",
            "base": swatch.background,
            "surface": swatch.surface,
            "foreground": swatch.ink,
            "accent": swatch.accent,
        ]
        for (k, v) in vars {
            payload[k] = v
        }
        return payload
    }
}

/// Decoded catalog of canonical Screen Look presets loaded from bundled `screen-look-presets.json`.
public struct ScreenLookCatalog: Codable, Equatable, Sendable {
    public static let defaultLookID = "trillion"

    public let defaultID: String
    public let presets: [ScreenLookPreset]

    enum CodingKeys: String, CodingKey {
        case defaultID = "default_id"
        case presets
    }

    public init(defaultID: String = ScreenLookCatalog.defaultLookID, presets: [ScreenLookPreset]) {
        self.defaultID = defaultID
        self.presets = presets
    }

    public static func fallback(from tokens: ThemeTokens) -> ScreenLookCatalog {
        let lightSwatch = ScreenLookSwatch(
            background: tokens.palette["surface_base"]?.light ?? "#F4F0E8",
            surface: tokens.palette["surface"]?.light ?? "#FFFDF8",
            accent: tokens.palette["canopy"]?.light ?? "#FF1D1D",
            ink: tokens.palette["ink"]?.light ?? "#191919"
        )
        let darkSwatch = ScreenLookSwatch(
            background: tokens.palette["surface_base"]?.dark ?? "#000000",
            surface: tokens.palette["surface"]?.dark ?? "#141414",
            accent: tokens.palette["canopy"]?.dark ?? "#FF1D1D",
            ink: tokens.palette["ink"]?.dark ?? "#FFFFFF"
        )
        let preset = ScreenLookPreset(
            id: defaultLookID,
            name: "Trillion",
            subtitle: "Warm paper & obsidian with thread red",
            sourceLightID: "trillion-light",
            sourceDarkID: "trillion-black",
            swatchLight: lightSwatch,
            swatchDark: darkSwatch,
            palette: tokens.palette
        )
        return ScreenLookCatalog(defaultID: defaultLookID, presets: [preset])
    }

    public static func load(
        from bundle: Bundle? = nil,
        fallbackTokens: ThemeTokens = .empty
    ) -> (catalog: ScreenLookCatalog, loadedFromBundle: Bool) {
        guard let data = ThemeTokens.loadBundledJSON(named: "screen-look-presets", from: bundle),
              let decoded = try? JSONDecoder().decode(ScreenLookCatalog.self, from: data),
              !decoded.presets.isEmpty else {
            return (fallback(from: fallbackTokens), false)
        }
        return (decoded, true)
    }

    public func preset(id: String) -> ScreenLookPreset? {
        let normalized = id.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return presets.first { $0.id.lowercased() == normalized }
    }

    public var defaultPreset: ScreenLookPreset {
        preset(id: defaultID) ?? presets[0]
    }
}

private struct OneLookRulesHeader: Decodable {
    struct Rule: Decodable {
        let id: String
    }
    let rules: [Rule]
}

/// xdive design tokens loaded at runtime from bundled Trillion `screen-look` DATA
/// (`screen-look-palette.json`, `screen-look-presets.json`, `colour-ladder.json`, and
/// `one-look-rules.json`, sourced from `Trillion-X/tool-registry/tools/screen-look`), with
/// safe compiled fallbacks only when a JSON key is absent.
public enum Theme {
    /// Posted on the main thread whenever the active Screen Look preset changes so
    /// native windows, popovers, and embedded WKWebViews refresh in lockstep.
    public static let lookDidChangeNotification = Notification.Name("XdiveScreenLookDidChange")

    private static let bootstrap: (
        tokens: ThemeTokens,
        loadedFromBundle: Bool,
        catalog: ScreenLookCatalog,
        presetsLoadedFromBundle: Bool,
        colourLadder: ColourLadderSpec,
        colourLadderLoaded: Bool,
        oneLookRuleCount: Int
    ) = {
        let paletteResult = ThemeTokens.load()
        let catalogResult = ScreenLookCatalog.load(fallbackTokens: paletteResult.tokens)
        let ladderData = ThemeTokens.loadBundledJSON(named: "colour-ladder")
        let decodedLadder = ladderData.flatMap { try? JSONDecoder().decode(ColourLadderSpec.self, from: $0) }
        let rulesData = ThemeTokens.loadBundledJSON(named: "one-look-rules")
        let decodedRules = rulesData.flatMap { try? JSONDecoder().decode(OneLookRulesHeader.self, from: $0) }
        return (
            tokens: paletteResult.tokens,
            loadedFromBundle: paletteResult.loadedFromBundle,
            catalog: catalogResult.catalog,
            presetsLoadedFromBundle: catalogResult.loadedFromBundle,
            colourLadder: decodedLadder ?? .compiledDefault,
            colourLadderLoaded: decodedLadder != nil,
            oneLookRuleCount: decodedRules?.rules.count ?? 0
        )
    }()

    private static let activeStateLock = NSLock()
    nonisolated(unsafe) private static var _activeLookID: String?
    nonisolated(unsafe) private static var _activeTokens: ThemeTokens?

    /// Decoded `screen-look-palette.json` loaded at startup from `Bundle.module`.
    public static var tokens: ThemeTokens { bootstrap.tokens }
    /// True when `screen-look-palette.json` was loaded from the app bundle at runtime.
    public static var loadedFromBundle: Bool { bootstrap.loadedFromBundle }
    /// Canonical Screen Look preset catalog decoded from bundled `screen-look-presets.json`.
    public static var catalog: ScreenLookCatalog { bootstrap.catalog }
    /// All available Screen Look presets in canonical display order.
    public static var presets: [ScreenLookPreset] { bootstrap.catalog.presets }
    /// True when `screen-look-presets.json` was loaded from the app bundle at runtime.
    public static var presetsLoadedFromBundle: Bool { bootstrap.presetsLoadedFromBundle }
    /// Canonical `colour-ladder.json` rules loaded from the app bundle at runtime.
    public static var colourLadder: ColourLadderSpec { bootstrap.colourLadder }
    /// True when `colour-ladder.json` was loaded from the app bundle at runtime.
    public static var colourLadderLoadedFromBundle: Bool { bootstrap.colourLadderLoaded }
    /// Number of canonical rules parsed from bundled `one-look-rules.json`.
    public static var oneLookRuleCount: Int { bootstrap.oneLookRuleCount }

    /// Identifier of the currently active Screen Look preset (defaults to `"trillion"`).
    public static var activeLookID: String {
        activeStateLock.lock()
        defer { activeStateLock.unlock() }
        return _activeLookID ?? bootstrap.catalog.defaultPreset.id
    }

    /// Currently active Screen Look preset metadata and swatches.
    public static var activePreset: ScreenLookPreset {
        let id = activeLookID
        return bootstrap.catalog.preset(id: id) ?? bootstrap.catalog.defaultPreset
    }

    /// Live runtime token set for the active Screen Look preset. Every dynamic `Theme.Palette`
    /// colour evaluates against this snapshot on each draw pass.
    public static var activeTokens: ThemeTokens {
        activeStateLock.lock()
        defer { activeStateLock.unlock() }
        return _activeTokens ?? bootstrap.catalog.defaultPreset.themeTokens(inheriting: bootstrap.tokens)
    }

    public static func preset(id: String) -> ScreenLookPreset? {
        bootstrap.catalog.preset(id: id)
    }

    /// Switches the active Screen Look preset across all native `Theme.Palette` dynamic colours.
    /// Unknown IDs degrade safely to the catalog default (`"trillion"`).
    @discardableResult
    public static func selectLook(_ id: String, notify: Bool = true) -> ScreenLookPreset {
        let resolved = bootstrap.catalog.preset(id: id) ?? bootstrap.catalog.defaultPreset
        let nextTokens = resolved.themeTokens(inheriting: bootstrap.tokens)
        activeStateLock.lock()
        let changed = _activeLookID != resolved.id
        _activeLookID = resolved.id
        _activeTokens = nextTokens
        activeStateLock.unlock()

        if notify && changed {
            let post = {
                NotificationCenter.default.post(
                    name: lookDidChangeNotification,
                    object: nil,
                    userInfo: ["lookID": resolved.id]
                )
            }
            if Thread.isMainThread {
                post()
            } else {
                DispatchQueue.main.async(execute: post)
            }
        }
        return resolved
    }

    /// Draws `view` again in the look that is selected now, keeping its scroll position, focus and text. SwiftUI holds on
    /// to a colour it has looked up until light or dark changes, so that setting goes away and comes back.
    public static func redrawInCurrentLook(_ view: NSView) {
        let appearance = view.appearance
        view.appearance = NSAppearance(named: isDark(view.effectiveAppearance) ? .aqua : .darkAqua)
        view.layoutSubtreeIfNeeded()
        view.appearance = appearance
    }

    /// Concrete CSS variable & look-ref payload for embedded WKWebViews (`screen-layer-host`).
    public static func webThemePayload(for id: String? = nil, isDark: Bool) -> [String: Any] {
        let preset = id.flatMap { bootstrap.catalog.preset(id: $0) } ?? activePreset
        return preset.webThemePayload(isDark: isDark)
    }

    /// True when `app` resolves to a dark appearance. Passing only dark names to
    /// `bestMatch(from:)` always returned non-nil even in light mode, rendering
    /// white text on light Liquid Glass.
    public static func isDark(_ app: NSAppearance) -> Bool {
        let match = app.bestMatch(from: [
            .aqua, .vibrantLight, .accessibilityHighContrastAqua,
            .darkAqua, .vibrantDark, .accessibilityHighContrastDarkAqua,
        ])
        return match == .darkAqua || match == .vibrantDark || match == .accessibilityHighContrastDarkAqua
    }

    /// Concrete SwiftUI `Color` decoded from a `#rgb`/`#rrggbb` string via `colour-ladder.json`.
    public static func color(hex raw: String?, fallback: UInt32 = 0x808080, alpha: Double = 1.0) -> Color {
        let parsed = parseHex(raw, fallback: fallback)
        return Color(nsColor: NSColor(hex: parsed, alpha: CGFloat(min(1.0, max(0.0, alpha)))))
    }

    /// Parses `#rgb`, `#rrggbb`, `#rgba`, or `#rrggbbaa` according to `colour-ladder.json`,
    /// degrading safely to `defaultHex` or the ladder's neutral grey (`#808080`) without throwing.
    public static func parseHex(
        _ raw: String?,
        fallback defaultHex: UInt32? = nil,
        ladder: ColourLadderSpec = Theme.colourLadder
    ) -> UInt32 {
        if let parsed = parseStrictHex(raw, allowedLengths: ladder.hexLengths) {
            return parsed
        }
        if let defaultHex {
            return defaultHex
        }
        return parseStrictHex(ladder.neutral, allowedLengths: [3, 6]) ?? 0x808080
    }

    private static func parseStrictHex(_ raw: String?, allowedLengths: [Int]) -> UInt32? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("#") else { return nil }
        let digits = String(trimmed.dropFirst())
        guard allowedLengths.contains(digits.count) else { return nil }
        let expanded: String
        switch digits.count {
        case 3:
            expanded = digits.map { "\($0)\($0)" }.joined()
        case 4:
            expanded = digits.prefix(3).map { "\($0)\($0)" }.joined()
        case 6:
            expanded = digits
        case 8:
            expanded = String(digits.prefix(6))
        default:
            return nil
        }
        return UInt32(expanded, radix: 16)
    }

    /// Light/dark colour from two hex values (alpha optional).
    static func dynamic(_ light: UInt32, _ dark: UInt32, la: CGFloat = 1, da: CGFloat = 1) -> Color {
        Color(nsColor: NSColor(name: nil) { app in
            isDark(app) ? NSColor(hex: dark, alpha: da) : NSColor(hex: light, alpha: la)
        })
    }

    /// Resolves a palette entry from `source` (or dynamically from `Theme.activeTokens` when `source` is nil),
    /// falling back to compiled defaults only if a key is missing.
    public static func resolvedColor(
        key: String,
        in source: ThemeTokens? = nil,
        fallbackLight: UInt32,
        fallbackDark: UInt32,
        fallbackLA: CGFloat = 1,
        fallbackDA: CGFloat = 1
    ) -> Color {
        if let fixed = source {
            guard let entry = fixed.palette[key] else {
                return dynamic(fallbackLight, fallbackDark, la: fallbackLA, da: fallbackDA)
            }
            let lightHex = parseHex(entry.light, fallback: fallbackLight)
            let darkHex = parseHex(entry.dark, fallback: fallbackDark)
            let la = CGFloat(min(1.0, max(0.0, entry.lightAlpha)))
            let da = CGFloat(min(1.0, max(0.0, entry.darkAlpha)))
            return dynamic(lightHex, darkHex, la: la, da: da)
        }
        return Color(nsColor: NSColor(name: nil) { app in
            let dark = isDark(app)
            if let entry = Theme.activeTokens.palette[key] {
                let hex = parseHex(dark ? entry.dark : entry.light, fallback: dark ? fallbackDark : fallbackLight)
                let alpha = CGFloat(min(1.0, max(0.0, dark ? entry.darkAlpha : entry.lightAlpha)))
                return NSColor(hex: hex, alpha: alpha)
            }
            return NSColor(hex: dark ? fallbackDark : fallbackLight, alpha: dark ? fallbackDA : fallbackLA)
        })
    }

    /// Resolves raw light/dark hex integers for a palette key (useful for verification tests).
    public static func resolvedHexPair(
        key: String,
        in source: ThemeTokens? = nil,
        fallbackLight: UInt32,
        fallbackDark: UInt32
    ) -> (light: UInt32, dark: UInt32) {
        let active = source ?? Theme.activeTokens
        guard let entry = active.palette[key] else {
            return (fallbackLight, fallbackDark)
        }
        return (
            parseHex(entry.light, fallback: fallbackLight),
            parseHex(entry.dark, fallback: fallbackDark)
        )
    }

    /// Canonical `screen-look` palette tokens loaded dynamically from the active Screen Look preset
    /// (`screen-look-presets.json` / `screen-look-palette.json`). Every property re-evaluates on
    /// appearance or Screen Look preset switches with zero restart required.
    public enum Palette {
        // Primary accent (`--accent-primary` / `--button-primary-bg`).
        public static let canopy = resolvedColor(key: "canopy", fallbackLight: 0xFF1D1D, fallbackDark: 0xFF1D1D)
        public static let canopyHi = resolvedColor(key: "canopy_hi", fallbackLight: 0xFF4141, fallbackDark: 0xFF4141)
        public static let canopyDeep = resolvedColor(key: "canopy_deep", fallbackLight: 0xE01212, fallbackDark: 0xE01212)
        public static let canopySoft = resolvedColor(key: "canopy_soft", fallbackLight: 0xFF1D1D, fallbackDark: 0xFF1D1D, fallbackLA: 0.11, fallbackDA: 0.18)
        public static let buttonPrimaryText = resolvedColor(key: "button_primary_text", fallbackLight: 0xFFFFFF, fallbackDark: 0xFFFFFF)

        // Semantic tones (`--color-info`, `--color-warning`, `--color-error`, `--color-success`).
        // `--color-error` stays distinct from `--accent-primary` per `one-look-rules.json`.
        public static let sky = resolvedColor(key: "sky", fallbackLight: 0x2563EB, fallbackDark: 0x6AA8FF)
        public static let hold = resolvedColor(key: "hold", fallbackLight: 0xB45309, fallbackDark: 0xF59E0B)
        public static let holdDeep = resolvedColor(key: "hold_deep", fallbackLight: 0x92400E, fallbackDark: 0xD97706)
        public static let cutaway = resolvedColor(key: "cutaway", fallbackLight: 0xB42318, fallbackDark: 0xFF6B6B)
        public static let landed = resolvedColor(key: "landed", fallbackLight: 0x16865C, fallbackDark: 0x4FCF94)
        public static let landedSoft = resolvedColor(key: "landed_soft", fallbackLight: 0x16865C, fallbackDark: 0x4FCF94, fallbackLA: 0.14, fallbackDA: 0.18)

        // Single ink ladder (`--ink`: `#191919` light / `#FFFFFF` dark; WCAG-verified steps).
        public static let ink = resolvedColor(key: "ink", fallbackLight: 0x191919, fallbackDark: 0xFFFFFF)
        public static let ink2 = resolvedColor(key: "ink_2", fallbackLight: 0x191919, fallbackDark: 0xFFFFFF, fallbackLA: 0.74, fallbackDA: 0.80)
        public static let ink3 = resolvedColor(key: "ink_3", fallbackLight: 0x191919, fallbackDark: 0xFFFFFF, fallbackLA: 0.60, fallbackDA: 0.64)
        public static let hairline = resolvedColor(key: "hairline", fallbackLight: 0x191919, fallbackDark: 0xFFFFFF, fallbackLA: 0.10, fallbackDA: 0.12)
        public static let hairlineStrong = resolvedColor(key: "hairline_strong", fallbackLight: 0x191919, fallbackDark: 0xFFFFFF, fallbackLA: 0.16, fallbackDA: 0.18)
        public static let focusBorder = resolvedColor(key: "focus_border", fallbackLight: 0x191919, fallbackDark: 0xFFFFFF, fallbackLA: 0.90, fallbackDA: 0.90)

        // Surfaces (`--surface-base`, `--surface-1..3`) & Liquid Glass translucent layers.
        public static let surfaceBase = resolvedColor(key: "surface_base", fallbackLight: 0xF4F0E8, fallbackDark: 0x000000)
        public static let surface = resolvedColor(key: "surface", fallbackLight: 0xFFFDF8, fallbackDark: 0x141414)
        public static let surfaceRaised = resolvedColor(key: "surface_raised", fallbackLight: 0xFFFEFC, fallbackDark: 0x1C1C1C)
        public static let surfaceSunken = resolvedColor(key: "surface_sunken", fallbackLight: 0xF4F0E8, fallbackDark: 0x0D0D0D)
        public static let glassWell = resolvedColor(key: "glass_well", fallbackLight: 0x191919, fallbackDark: 0xFFFFFF, fallbackLA: 0.045, fallbackDA: 0.065)
        public static let glassElevated = resolvedColor(key: "glass_elevated", fallbackLight: 0xFFFFFF, fallbackDark: 0xFFFFFF, fallbackLA: 0.95, fallbackDA: 0.14)
        public static let glassHover = resolvedColor(key: "glass_hover", fallbackLight: 0x191919, fallbackDark: 0xFFFFFF, fallbackLA: 0.065, fallbackDA: 0.095)
        public static let glassBorder = resolvedColor(key: "glass_border", fallbackLight: 0x191919, fallbackDark: 0xFFFFFF, fallbackLA: 0.11, fallbackDA: 0.14)
        public static let glassRim = resolvedColor(key: "glass_rim", fallbackLight: 0xFFFFFF, fallbackDark: 0xFFFFFF, fallbackLA: 0.80, fallbackDA: 0.18)
        public static let materialTint = resolvedColor(key: "material_tint", fallbackLight: 0xFFFDF8, fallbackDark: 0x141414, fallbackLA: 0.82, fallbackDA: 0.84)
        /// Grounded, high-contrast Liquid Glass backing for the menu-bar popover (96% opacity
        /// deep obsidian `#141416` in dark / crisp pure `#FFFFFF` in light, layered over a
        /// native macOS `.popover` blur backdrop) so text never washes out or turns see-through
        /// over bright webpages while WindowServer renders an unclipped native popover shadow.
        public static let popoverGlassBacking = resolvedColor(key: "popover_glass_backing", fallbackLight: 0xFFFFFF, fallbackDark: 0x141416, fallbackLA: 0.96, fallbackDA: 0.96)
        public static let stratos = resolvedColor(key: "stratos", fallbackLight: 0x0D0D0D, fallbackDark: 0x0D0D0D)

        // Button face depth tokens (`resolveScreenLookButton` / `ButtonLook.swift`).
        public static let buttonSheenTop = Color(.sRGB, red: 1, green: 1, blue: 1, opacity: 0.16)
        public static let buttonSheenBottom = Color(.sRGB, red: 0, green: 0, blue: 0, opacity: 0.10)
        public static let buttonEdge = Color(.sRGB, red: 0, green: 0, blue: 0, opacity: 0.22)
        public static let buttonHighlight = Color(.sRGB, red: 1, green: 1, blue: 1, opacity: 0.30)
        public static let buttonPressedHighlight = Color(.sRGB, red: 0, green: 0, blue: 0, opacity: 0.12)
        public static let buttonContact = Color(.sRGB, red: 0.098, green: 0.098, blue: 0.098, opacity: 0.16)
        public static let buttonShadow = Color(.sRGB, red: 0.098, green: 0.098, blue: 0.098, opacity: 0.14)

        // Optical Liquid Glass prism refraction spectrum (derived from screen-look
        // semantic spectrum: champagne-hold, thread-red canopy, iridescent violet, cobalt-sky).
        public static let prismWarm = resolvedColor(key: "prism_warm", fallbackLight: 0xF5D08A, fallbackDark: 0xFFE4A3, fallbackLA: 0.30, fallbackDA: 0.34)
        public static let prismCoral = resolvedColor(key: "prism_coral", fallbackLight: 0xFF1D1D, fallbackDark: 0xFF3B30, fallbackLA: 0.16, fallbackDA: 0.26)
        public static let prismViolet = resolvedColor(key: "prism_violet", fallbackLight: 0x7C4DFF, fallbackDark: 0x8B5CF6, fallbackLA: 0.14, fallbackDA: 0.24)
        public static let prismCobalt = resolvedColor(key: "prism_cobalt", fallbackLight: 0x2563EB, fallbackDark: 0x3B82F6, fallbackLA: 0.16, fallbackDA: 0.28)
        public static let emblemFill = resolvedColor(key: "emblem_fill", fallbackLight: 0x191919, fallbackDark: 0x16161A)
        public static let emblemInk = Color(.sRGB, red: 1, green: 1, blue: 1, opacity: 1)
    }

    public enum Gradient {
        public static func colors(for s: BuddyState) -> [Color] {
            switch s {
            case .waiting, .paused: return [Palette.hold.opacity(0.85), Palette.hold, Palette.holdDeep]
            case .error: return [Palette.cutaway.opacity(0.85), Palette.cutaway, Palette.cutaway]
            default: return [Palette.canopyHi, Palette.canopy, Palette.canopyDeep]
            }
        }
        public static func body(for s: BuddyState) -> LinearGradient {
            LinearGradient(colors: colors(for: s), startPoint: .topLeading, endPoint: .bottomTrailing)
        }
        /// Altitude: high (cool) to horizon (warm), for onboarding art.
        public static let altitude = LinearGradient(
            colors: [Color(nsColor: NSColor(hex: 0x8DB3EC)), Color(nsColor: NSColor(hex: 0xC9D3EA)), Color(nsColor: NSColor(hex: 0xF6C9A8)), Color(nsColor: NSColor(hex: 0xF4A27C))],
            startPoint: .top, endPoint: .bottom)
    }

    public enum Typography {
        public static let display = Font.system(size: 26, weight: .semibold)
        public static let title = Font.system(size: 15, weight: .semibold)
        public static let headline = Font.system(size: 13, weight: .semibold)
        public static let body = Font.system(size: 13)
        public static let bubble = Font.system(size: 13.5, weight: .medium)
        public static let label = Font.system(size: 12, weight: .semibold)
        public static let callout = Font.system(size: 12)
        public static let caption = Font.system(size: 11, weight: .medium)
        public static let mono = Font.system(size: 11, weight: .regular).monospacedDigit()
        public static let monoStrong = Font.system(size: 11, weight: .semibold).monospacedDigit()
    }

    /// Strict concentric corner ladder derived from `screen-look`:
    /// - Equal corner inset prerequisite: at any nested corner, leading/horizontal inset MUST equal vertical inset (`insetX == insetY`).
    /// - Concentric equations: `inner = max(minimum, outer - inset)` and `outer = inner + inset`, with matched `.continuous` curvature.
    public enum Radius {
        /// Exact concentric inner corner radius for a child inset equally by `inset` from an outer `.continuous` container.
        public static func concentricInner(outer: CGFloat, inset: CGFloat, minimum: CGFloat = 0) -> CGFloat {
            max(minimum, outer - max(0, inset))
        }

        /// Exact concentric outer corner radius for a container wrapping a child of `inner` radius with equal corner `inset`.
        public static func concentricOuter(inner: CGFloat, inset: CGFloat) -> CGFloat {
            max(0, inner) + max(0, inset)
        }

        /// Verifies both the equal-corner-inset prerequisite (`|insetX - insetY| <= tolerance`)
        /// and exact concentric radius parity (`|inner - max(0, outer - inset)| <= tolerance`).
        public static func isConcentric(
            outer: CGFloat,
            inner: CGFloat,
            insetX: CGFloat,
            insetY: CGFloat,
            tolerance: CGFloat = 0.5
        ) -> Bool {
            guard abs(insetX - insetY) <= tolerance else { return false }
            let inset = (insetX + insetY) / 2
            return abs(inner - concentricInner(outer: outer, inset: inset)) <= tolerance
        }

        /// Backwards-compatible alias for `concentricInner(outer:inset:)`.
        public static func nested(in outer: CGFloat, gap: CGFloat) -> CGFloat {
            concentricInner(outer: outer, inset: gap)
        }

        /// Native macOS 26 Tahoe unified-toolbar window corner radius (`NSThemeFrame` = 26pt continuous).
        public static let tahoeWindow: CGFloat = 26
        /// Native macOS 26 Tahoe symmetric floating sidebar inset (`L = T = B = 8pt`).
        public static let tahoeSidebarInset: CGFloat = 8
        /// Native macOS 26 Tahoe floating Liquid Glass sidebar corner radius (`26 - 8 = 18pt` continuous).
        public static let tahoeSidebar: CGFloat = concentricInner(outer: tahoeWindow, inset: tahoeSidebarInset)

        public static let popover: CGFloat = CGFloat(Theme.tokens.radius?.popover ?? 24)
        public static let bubble: CGFloat = CGFloat(Theme.tokens.radius?.bubble ?? 14)
        public static let window: CGFloat = CGFloat(Theme.tokens.radius?.window ?? 12)
        public static let card: CGFloat = concentricInner(outer: popover, inset: Space.popoverPadding) // 12
        public static let field: CGFloat = concentricInner(outer: popover, inset: Space.popoverPadding) // 12
        public static let segment: CGFloat = concentricInner(outer: field, inset: 3) // 9
        public static let button: CGFloat = CGFloat(Theme.tokens.radius?.button ?? 8)
        public static let innerControl: CGFloat = concentricInner(outer: field, inset: 6) // 6
        public static let chip: CGFloat = CGFloat(Theme.tokens.radius?.chip ?? 6)
        public static let keycap: CGFloat = CGFloat(Theme.tokens.radius?.keycap ?? 6)
    }

    public enum Space {
        public static let s4: CGFloat = CGFloat(Theme.tokens.space?.s4 ?? 4)
        public static let s6: CGFloat = CGFloat(Theme.tokens.space?.s6 ?? 6)
        public static let s8: CGFloat = CGFloat(Theme.tokens.space?.s8 ?? 8)
        public static let s12: CGFloat = CGFloat(Theme.tokens.space?.s12 ?? 12)
        public static let s16: CGFloat = CGFloat(Theme.tokens.space?.s16 ?? 16)
        public static let s20: CGFloat = CGFloat(Theme.tokens.space?.s20 ?? 20)
        public static let s24: CGFloat = CGFloat(Theme.tokens.space?.s24 ?? 24)
        public static let s32: CGFloat = CGFloat(Theme.tokens.space?.s32 ?? 32)
        public static let popoverPadding: CGFloat = CGFloat(Theme.tokens.space?.popoverPadding ?? 12)
    }

    public enum Motion {
        /// Set by a test, so both answers are tested whatever this Mac is set to.
        @TaskLocal static var reduceInTest: Bool?
        public static var reduce: Bool { reduceInTest ?? NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }
        public static var reducedDuration: Double { Theme.tokens.motion?.reducedDuration ?? 0.15 }

        /// Canonical transitions-ds curves loaded from bundled DATA (`screen-look-palette.json`).
        public static var smoothOutCurve: (Double, Double, Double, Double) {
            let c = Theme.tokens.motion?.smoothOutCurve
            if let c, c.count == 4 { return (c[0], c[1], c[2], c[3]) }
            return (0.22, 1.0, 0.36, 1.0)
        }
        public static var drawerCurve: (Double, Double, Double, Double) {
            let c = Theme.tokens.motion?.drawerCurve
            if let c, c.count == 4 { return (c[0], c[1], c[2], c[3]) }
            return (0.32, 0.72, 0.0, 1.0)
        }

        /// Spatial scales from DATA (neutralized to 1.0 when Reduce Motion is active).
        public static var pressScaleValue: CGFloat { CGFloat(Theme.tokens.motion?.pressScale ?? 0.97) }
        public static var pressScaleIconValue: CGFloat { CGFloat(Theme.tokens.motion?.pressScaleIcon ?? 0.95) }
        public static var pressScale: CGFloat { reduce ? 1.0 : pressScaleValue }
        public static var pressScaleIcon: CGFloat { reduce ? 1.0 : pressScaleIconValue }
        public static var surfacePreScaleDialog: CGFloat { CGFloat(Theme.tokens.motion?.surfacePreScaleDialog ?? 0.96) }
        public static var surfacePreScaleDropdown: CGFloat { CGFloat(Theme.tokens.motion?.surfacePreScaleDropdown ?? 0.97) }
        public static var surfacePreScaleDropdownExit: CGFloat { CGFloat(Theme.tokens.motion?.surfacePreScaleDropdownExit ?? 0.99) }
        public static var surfacePreScaleTooltip: CGFloat { CGFloat(Theme.tokens.motion?.surfacePreScaleTooltip ?? 0.98) }

        /// Smooth-out easing (`cubic-bezier(0.22, 1, 0.36, 1)`); degrades to a quiet opacity fade under Reduce Motion.
        public static func smoothOut(duration: Double) -> Animation {
            if reduce { return .easeOut(duration: reducedDuration) }
            let c = smoothOutCurve
            return .timingCurve(c.0, c.1, c.2, c.3, duration: duration)
        }

        /// Sheet / drawer easing (`cubic-bezier(0.32, 0.72, 0, 1)`); degrades to a quiet opacity fade under Reduce Motion.
        public static func drawer(duration: Double) -> Animation {
            if reduce { return .easeOut(duration: reducedDuration) }
            let c = drawerCurve
            return .timingCurve(c.0, c.1, c.2, c.3, duration: duration)
        }

        /// Semantic enter/exit & tactile animations (transitions-ds 1:1).
        public static var overlayEnter: Animation { smoothOut(duration: Theme.Duration.overlayEnter) }
        public static var overlayExit: Animation { smoothOut(duration: Theme.Duration.overlayExit) }
        public static var sheetEnter: Animation { drawer(duration: Theme.Duration.sheetEnter) }
        public static var sheetExit: Animation { smoothOut(duration: Theme.Duration.sheetExit) }
        public static var pressDown: Animation {
            reduce ? .easeOut(duration: Theme.Duration.press) : .easeOut(duration: Theme.Duration.press)
        }
        public static var pressRelease: Animation { smoothOut(duration: Theme.Duration.release) }
        public static var tooltipEnter: Animation { .easeOut(duration: Theme.Duration.tooltipEnter) }
        public static var tooltipExit: Animation { .linear(duration: Theme.Duration.tooltipExit) }

        static func spring(_ r: Double, _ d: Double) -> Animation {
            reduce ? .easeOut(duration: reducedDuration) : .spring(response: r, dampingFraction: d)
        }
        public static var snappy: Animation {
            let t = Theme.tokens.motion?.snappy ?? ThemeSpringToken(response: 0.28, dampingFraction: 0.82)
            return spring(t.response, t.dampingFraction)
        }
        public static var buddy: Animation {
            let t = Theme.tokens.motion?.buddy ?? ThemeSpringToken(response: 0.42, dampingFraction: 0.72)
            return spring(t.response, t.dampingFraction)
        }
        public static var soft: Animation {
            let t = Theme.tokens.motion?.soft ?? ThemeSpringToken(response: 0.55, dampingFraction: 0.90)
            return spring(t.response, t.dampingFraction)
        }
        public static var pop: Animation {
            let t = Theme.tokens.motion?.pop ?? ThemeSpringToken(response: 0.32, dampingFraction: 0.60)
            return spring(t.response, t.dampingFraction)
        }
    }

    public enum Duration {
        public static let micro = Theme.tokens.duration?.micro ?? 0.12
        public static let fast = Theme.tokens.duration?.fast ?? 0.18
        public static let base = Theme.tokens.duration?.base ?? 0.24
        public static let slow = Theme.tokens.duration?.slow ?? 0.40
        public static let hoverIn = Theme.tokens.duration?.hoverIn ?? 0.12
        public static let hoverOut = Theme.tokens.duration?.hoverOut ?? 0.20
        public static let press = Theme.tokens.duration?.press ?? 0.08
        public static let release = Theme.tokens.duration?.release ?? 0.15
        public static let overlayEnter = Theme.tokens.duration?.overlayEnter ?? 0.25
        public static let overlayExit = Theme.tokens.duration?.overlayExit ?? 0.15
        public static let sheetEnter = Theme.tokens.duration?.sheetEnter ?? 0.40
        public static let sheetExit = Theme.tokens.duration?.sheetExit ?? 0.25
        public static let toastEnter = Theme.tokens.duration?.toastEnter ?? 0.35
        public static let toastExit = Theme.tokens.duration?.toastExit ?? 0.25
        public static let tooltipEnter = Theme.tokens.duration?.tooltipEnter ?? 0.15
        public static let tooltipExit = Theme.tokens.duration?.tooltipExit ?? 0.0
        public static let stagger = Theme.tokens.duration?.stagger ?? 0.04
    }

    public enum Buddy {
        public static let size: CGFloat = 28
        public static let tip = CGPoint(x: 3, y: 3)
        public static let tipToCenter = CGSize(width: 13, height: 13)
        public static let restOffset = CGSize(width: 24, height: 20)
        public static let breathPeriod: Double = 3.6
        public static func flightDuration(_ d: CGFloat) -> Double { min(max(Double(d) / 900, 0.55), 1.2) / speed.factor }

        /// How fast the companion glides to a target (Settings > General).
        public enum Speed: String, CaseIterable, Sendable {
            case slow, normal, fast
            public var factor: Double { self == .slow ? 0.65 : self == .fast ? 1.6 : 1 }
        }
        nonisolated(unsafe) public static var speed: Speed = .normal
        public static func arcLift(_ d: CGFloat) -> CGFloat { min(d * 0.22, 110) }
        public static let trailSamples = 12
        public static let trailStep: Double = 0.022
        public static let maxTilt: Double = 40
        public static let pillGap: CGFloat = 22
    }

    public enum Accessibility {
        public static var increaseContrast: Bool { NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast }
        public static var reduceTransparency: Bool { NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency }
    }
}

/// What the companion shows. One mapping from protocol labels, in one place.
public enum BuddyState: String, CaseIterable, Sendable {
    case idle, listening, thinking, working, waiting, paused, error, done

    public init(label: String) {
        switch label {
        case "Listening": self = .listening
        case "Thinking": self = .thinking
        case "Working": self = .working
        case "Paused": self = .paused
        case "Waiting for you": self = .waiting
        default: self = .idle
        }
    }

    public var word: String {
        switch self {
        case .idle: return ""
        case .listening: return "Listening"
        case .thinking: return "Thinking"
        case .working: return "Working"
        case .waiting: return "Waiting for you"
        case .paused: return "Paused"
        case .error: return "Error"
        case .done: return "Done"
        }
    }

    public var dot: Color {
        switch self {
        case .waiting, .paused: return Theme.Palette.hold
        case .error: return Theme.Palette.cutaway
        case .done: return Theme.Palette.landed
        default: return Theme.Palette.canopy
        }
    }
}

extension NSColor {
    convenience init(hex: UInt32, alpha: CGFloat = 1) {
        self.init(srgbRed: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255,
                  blue: CGFloat(hex & 0xFF) / 255, alpha: alpha)
    }
}

/// Material that honours Reduce Transparency and Increase Contrast.
public struct FloatingSurface<S: Shape>: ViewModifier {
    let shape: S
    let material: Material
    public func body(content: Content) -> some View {
        let solid = Theme.Accessibility.reduceTransparency || Theme.Accessibility.increaseContrast
            || ProcessInfo.processInfo.environment["XDIVE_SOLID"] == "1"
        content
            .background {
                if solid {
                    shape.fill(Theme.Palette.surface)
                } else {
                    shape.fill(material).overlay(shape.fill(Theme.Palette.materialTint))
                }
            }
            .overlay(shape.stroke(Theme.Accessibility.increaseContrast ? Theme.Palette.ink.opacity(0.35) : Theme.Palette.hairline,
                                  lineWidth: Theme.Accessibility.increaseContrast ? 1 : 0.5))
            .shadow(color: .black.opacity(0.16), radius: 9, y: 6)
            .shadow(color: .black.opacity(0.10), radius: 1, y: 1)
    }
}

extension View {
    public func floatingSurface<S: Shape>(_ shape: S, material: Material = .ultraThinMaterial) -> some View {
        modifier(FloatingSurface(shape: shape, material: material))
    }
}

/// Crisp geometric `xdive` vector monogram on a 24×24 coordinate grid:
/// an upper downward dive chevron (`V`) mirrored by a lower chevron (`^`)
/// separated by a razor-sharp waist gap to form a kinetic geometric `X`.
/// Scales cleanly from 16pt menu-bar template icons up to large brand marks.
public struct XdiveLogoShape: Shape {
    public init() {}

    public static let upperChevronPoints: [(CGFloat, CGFloat)] = [
        (3.6, 3.2), (8.0, 3.2), (12.0, 7.4), (16.0, 3.2), (20.4, 3.2), (12.0, 12.0),
    ]

    public static let lowerChevronPoints: [(CGFloat, CGFloat)] = [
        (3.6, 20.8), (12.0, 12.0), (20.4, 20.8), (16.0, 20.8), (12.0, 16.6), (8.0, 20.8),
    ]

    public func path(in rect: CGRect) -> Path {
        let sx = rect.width / 24
        let sy = rect.height / 24
        func pt(_ raw: (CGFloat, CGFloat)) -> CGPoint {
            CGPoint(x: rect.minX + raw.0 * sx, y: rect.minY + raw.1 * sy)
        }
        var path = Path()
        for polygon in [Self.upperChevronPoints, Self.lowerChevronPoints] {
            guard let first = polygon.first else { continue }
            path.move(to: pt(first))
            for raw in polygon.dropFirst() {
                path.addLine(to: pt(raw))
            }
            path.closeSubpath()
        }
        return path
    }
}
