import Foundation
import SwiftUI

/// Centralized visual tokens for `XdiveRoomKit`.
/// All colors, typography, radii, and spacing live in this single file so views
/// remain free of inline color or font literals and host apps can inject custom looks.
public struct XdiveLookTokens: Sendable, Equatable {
    public struct RGBA: Sendable, Equatable {
        public let r: Double
        public let g: Double
        public let b: Double
        public let a: Double

        public init(r: Double, g: Double, b: Double, a: Double = 1.0) {
            self.r = r
            self.g = g
            self.b = b
            self.a = a
        }

        public init(hex: UInt32, alpha: Double = 1.0) {
            self.r = Double((hex >> 16) & 0xFF) / 255.0
            self.g = Double((hex >> 8) & 0xFF) / 255.0
            self.b = Double(hex & 0xFF) / 255.0
            self.a = alpha
        }

        public var color: Color {
            Color(.sRGB, red: r, green: g, blue: b, opacity: a)
        }

        public func withOpacity(_ opacity: Double) -> Color {
            Color(.sRGB, red: r, green: g, blue: b, opacity: opacity)
        }

        public var simd4: SIMD4<Float> {
            SIMD4<Float>(Float(r), Float(g), Float(b), Float(a))
        }

        public var cssHex: String {
            let ri = Int((min(max(r, 0), 1) * 255.0).rounded())
            let gi = Int((min(max(g, 0), 1) * 255.0).rounded())
            let bi = Int((min(max(b, 0), 1) * 255.0).rounded())
            return String(format: "#%02X%02X%02X", ri, gi, bi)
        }
    }

    public var id: String
    public var isDark: Bool

    // Surfaces
    public var background: RGBA
    public var surface: RGBA
    public var surfaceRaised: RGBA
    public var surfaceOverlay: RGBA
    public var hairline: RGBA

    // Foreground
    public var ink: RGBA
    public var inkSecondary: RGBA
    public var inkOnAccent: RGBA
    public var inkOnDarkSurface: RGBA

    // Accents & states
    public var brandAccent: RGBA
    public var metallicHighlight: RGBA
    public var metallicMid: RGBA
    public var metallicDeep: RGBA
    public var portalGlow: RGBA
    public var success: RGBA
    public var warning: RGBA
    public var danger: RGBA
    public var info: RGBA

    // Island / fixed dark surface
    public var islandSurface: RGBA

    // Geometry
    public var radiusOuter: CGFloat
    public var radiusInner: CGFloat
    public var radiusControl: CGFloat
    public var topBarHeight: CGFloat
    public var minTapTarget: CGFloat
    public var spacingXS: CGFloat
    public var spacingSM: CGFloat
    public var spacingMD: CGFloat
    public var spacingLG: CGFloat

    public init(
        id: String,
        isDark: Bool,
        background: RGBA,
        surface: RGBA,
        surfaceRaised: RGBA,
        surfaceOverlay: RGBA,
        hairline: RGBA,
        ink: RGBA,
        inkSecondary: RGBA,
        inkOnAccent: RGBA,
        inkOnDarkSurface: RGBA,
        brandAccent: RGBA,
        metallicHighlight: RGBA,
        metallicMid: RGBA,
        metallicDeep: RGBA,
        portalGlow: RGBA,
        success: RGBA,
        warning: RGBA,
        danger: RGBA,
        info: RGBA,
        islandSurface: RGBA,
        radiusOuter: CGFloat = 20,
        radiusInner: CGFloat = 14,
        radiusControl: CGFloat = 12,
        topBarHeight: CGFloat = 36,
        minTapTarget: CGFloat = 44,
        spacingXS: CGFloat = 4,
        spacingSM: CGFloat = 8,
        spacingMD: CGFloat = 12,
        spacingLG: CGFloat = 16
    ) {
        self.id = id
        self.isDark = isDark
        self.background = background
        self.surface = surface
        self.surfaceRaised = surfaceRaised
        self.surfaceOverlay = surfaceOverlay
        self.hairline = hairline
        self.ink = ink
        self.inkSecondary = inkSecondary
        self.inkOnAccent = inkOnAccent
        self.inkOnDarkSurface = inkOnDarkSurface
        self.brandAccent = brandAccent
        self.metallicHighlight = metallicHighlight
        self.metallicMid = metallicMid
        self.metallicDeep = metallicDeep
        self.portalGlow = portalGlow
        self.success = success
        self.warning = warning
        self.danger = danger
        self.info = info
        self.islandSurface = islandSurface
        self.radiusOuter = radiusOuter
        self.radiusInner = radiusInner
        self.radiusControl = radiusControl
        self.topBarHeight = topBarHeight
        self.minTapTarget = minTapTarget
        self.spacingXS = spacingXS
        self.spacingSM = spacingSM
        self.spacingMD = spacingMD
        self.spacingLG = spacingLG
    }

    /// Canonical xdive Pitch Obsidian dark theme.
    public static let obsidian = XdiveLookTokens(
        id: "xdive-obsidian",
        isDark: true,
        background: RGBA(hex: 0x0B0B0D),
        surface: RGBA(hex: 0x151518),
        surfaceRaised: RGBA(hex: 0x1E1E24),
        surfaceOverlay: RGBA(hex: 0x121216, alpha: 0.88),
        hairline: RGBA(hex: 0xF4F0E8, alpha: 0.14),
        ink: RGBA(hex: 0xF4F0E8),
        inkSecondary: RGBA(hex: 0xF4F0E8, alpha: 0.64),
        inkOnAccent: RGBA(hex: 0xFFFDF8),
        inkOnDarkSurface: RGBA(hex: 0xF4F0E8),
        brandAccent: RGBA(hex: 0xFF1D1D),
        metallicHighlight: RGBA(hex: 0xEEF0F4),
        metallicMid: RGBA(hex: 0x8E939E),
        metallicDeep: RGBA(hex: 0x26282E),
        portalGlow: RGBA(hex: 0xFF4D4D),
        success: RGBA(hex: 0x2BD576),
        warning: RGBA(hex: 0xF5B638),
        danger: RGBA(hex: 0xFF1D1D),
        info: RGBA(hex: 0x6AA8FF),
        islandSurface: RGBA(hex: 0x0B0B0D)
    )

    /// Canonical xdive Warm Paper light theme.
    public static let warmPaper = XdiveLookTokens(
        id: "xdive-warm-paper",
        isDark: false,
        background: RGBA(hex: 0xF4F0E8),
        surface: RGBA(hex: 0xFFFDF8),
        surfaceRaised: RGBA(hex: 0xECE6DA),
        surfaceOverlay: RGBA(hex: 0xFFFDF8, alpha: 0.90),
        hairline: RGBA(hex: 0x191919, alpha: 0.12),
        ink: RGBA(hex: 0x191919),
        inkSecondary: RGBA(hex: 0x191919, alpha: 0.60),
        inkOnAccent: RGBA(hex: 0xFFFDF8),
        inkOnDarkSurface: RGBA(hex: 0xF4F0E8),
        brandAccent: RGBA(hex: 0xFF1D1D),
        metallicHighlight: RGBA(hex: 0xFAF9F6),
        metallicMid: RGBA(hex: 0x9398A2),
        metallicDeep: RGBA(hex: 0x35373E),
        portalGlow: RGBA(hex: 0xFF1D1D),
        success: RGBA(hex: 0x1B9B54),
        warning: RGBA(hex: 0xC48400),
        danger: RGBA(hex: 0xD91818),
        info: RGBA(hex: 0x2F6FE0),
        islandSurface: RGBA(hex: 0x0B0B0D)
    )

    public static func defaultTokens(for colorScheme: ColorScheme) -> XdiveLookTokens {
        colorScheme == .dark ? .obsidian : .warmPaper
    }

    // Convenience SwiftUI Colors
    public var backgroundColor: Color { background.color }
    public var surfaceColor: Color { surface.color }
    public var surfaceRaisedColor: Color { surfaceRaised.color }
    public var surfaceOverlayColor: Color { surfaceOverlay.color }
    public var hairlineColor: Color { hairline.color }
    public var inkColor: Color { ink.color }
    public var inkSecondaryColor: Color { inkSecondary.color }
    public var inkOnAccentColor: Color { inkOnAccent.color }
    public var inkOnDarkSurfaceColor: Color { inkOnDarkSurface.color }
    public var brandAccentColor: Color { brandAccent.color }
    public var metallicHighlightColor: Color { metallicHighlight.color }
    public var metallicMidColor: Color { metallicMid.color }
    public var metallicDeepColor: Color { metallicDeep.color }
    public var portalGlowColor: Color { portalGlow.color }
    public var successColor: Color { success.color }
    public var warningColor: Color { warning.color }
    public var dangerColor: Color { danger.color }
    public var infoColor: Color { info.color }
    public var islandSurfaceColor: Color { islandSurface.color }
    public var clearColor: Color { Color.clear }

    /// Parses a CSS hex string (`#RGB`, `#RRGGBB`, or `#RRGGBBAA`) handed over as open room data.
    /// Falls back cleanly to `brandAccent` when malformed so views never fail or inject literals.
    public func color(fromCSS css: String?) -> Color {
        guard let raw = css?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return brandAccentColor
        }
        let cleaned = raw.hasPrefix("#") ? String(raw.dropFirst()) : raw
        let chars = Array(cleaned)
        let expanded: String
        switch chars.count {
        case 3:
            expanded = chars.map { "\($0)\($0)" }.joined() + "FF"
        case 4:
            expanded = chars.map { "\($0)\($0)" }.joined()
        case 6:
            expanded = cleaned + "FF"
        case 8:
            expanded = cleaned
        default:
            return brandAccentColor
        }
        guard let value = UInt64(expanded, radix: 16) else {
            return brandAccentColor
        }
        let r = Double((value >> 24) & 0xFF) / 255.0
        let g = Double((value >> 16) & 0xFF) / 255.0
        let b = Double((value >> 8) & 0xFF) / 255.0
        let a = Double(value & 0xFF) / 255.0
        return Color(.sRGB, red: r, green: g, blue: b, opacity: a)
    }
}

public enum XdiveTypographyRole: Sendable {
    case display
    case title
    case headline
    case body
    case callout
    case caption
    case micro
    case mono
    case symbol(CGFloat)
}

public extension XdiveLookTokens {
    func font(_ role: XdiveTypographyRole, weight: Font.Weight? = nil) -> Font {
        switch role {
        case .display:
            return Font.system(size: 26, weight: weight ?? .bold, design: .rounded)
        case .title:
            return Font.system(size: 19, weight: weight ?? .semibold, design: .rounded)
        case .headline:
            return Font.system(size: 15, weight: weight ?? .semibold, design: .default)
        case .body:
            return Font.system(size: 14, weight: weight ?? .regular, design: .default)
        case .callout:
            return Font.system(size: 13, weight: weight ?? .medium, design: .default)
        case .caption:
            return Font.system(size: 11, weight: weight ?? .medium, design: .default)
        case .micro:
            return Font.system(size: 10, weight: weight ?? .semibold, design: .rounded)
        case .mono:
            return Font.system(size: 12, weight: weight ?? .medium, design: .monospaced)
        case let .symbol(size):
            return Font.system(size: size, weight: weight ?? .semibold, design: .default)
        }
    }
}

/// Host application injection contract so `XdiveRoomKit` stays 100% decoupled
/// from any single consumer app, bundle ID, or account service.
public struct XdiveHostConfig: Sendable, Equatable {
    public var appDisplayName: String
    public var urlScheme: String
    public var defaultJoinOrigin: URL
    public var relayOrigins: [URL]
    public var keychainService: String
    public var appGroupSuite: String?
    public var lightTokens: XdiveLookTokens
    public var darkTokens: XdiveLookTokens
    public var watchMaxCards: Int

    public init(
        appDisplayName: String = "xdive",
        urlScheme: String = "xdive",
        defaultJoinOrigin: URL = URL(string: "https://join.goxdive.com")!,
        relayOrigins: [URL] = [],
        keychainService: String = "ai.xdive.watch.room-tokens",
        appGroupSuite: String? = nil,
        lightTokens: XdiveLookTokens = .warmPaper,
        darkTokens: XdiveLookTokens = .obsidian,
        watchMaxCards: Int = 6
    ) {
        self.appDisplayName = appDisplayName
        self.urlScheme = urlScheme
        self.defaultJoinOrigin = defaultJoinOrigin
        self.relayOrigins = relayOrigins
        self.keychainService = keychainService
        self.appGroupSuite = appGroupSuite
        self.lightTokens = lightTokens
        self.darkTokens = darkTokens
        self.watchMaxCards = max(1, min(watchMaxCards, 12))
    }

    public static let `default` = XdiveHostConfig()

    public func tokens(for colorScheme: ColorScheme) -> XdiveLookTokens {
        colorScheme == .dark ? darkTokens : lightTokens
    }
}

private struct XdiveLookTokensKey: EnvironmentKey {
    static let defaultValue: XdiveLookTokens = .obsidian
}

private struct XdiveHostConfigKey: EnvironmentKey {
    static let defaultValue: XdiveHostConfig = .default
}

public extension EnvironmentValues {
    var xdiveLook: XdiveLookTokens {
        get { self[XdiveLookTokensKey.self] }
        set { self[XdiveLookTokensKey.self] = newValue }
    }

    var xdiveHostConfig: XdiveHostConfig {
        get { self[XdiveHostConfigKey.self] }
        set { self[XdiveHostConfigKey.self] = newValue }
    }
}

public extension View {
    func xdiveLook(_ tokens: XdiveLookTokens) -> some View {
        environment(\.xdiveLook, tokens)
    }

    func xdiveHostConfig(_ config: XdiveHostConfig) -> some View {
        environment(\.xdiveHostConfig, config)
    }
}
