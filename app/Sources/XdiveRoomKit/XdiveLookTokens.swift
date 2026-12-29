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

        /// A colour a room hands over as CSS (`#RGB`, `#RGBA`, `#RRGGBB`, `#RRGGBBAA`); nil for anything else.
        public init?(css: String?) {
            var hex = (css ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if hex.hasPrefix("#") { hex.removeFirst() }
            if hex.count == 3 || hex.count == 4 { hex = hex.map { "\($0)\($0)" }.joined() }
            if hex.count == 6 { hex += "FF" }
            guard hex.count == 8, let value = UInt64(hex, radix: 16) else { return nil }
            self.init(hex: UInt32(value >> 8), alpha: Double(value & 0xFF) / 255)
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

    /// The look's own faces by role and weight ("text-medium", "display-semibold"), as font names. Empty: the system's.
    public var faces: [String: String] = [:]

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
    /// The shade under something that floats.
    public var shadeColor: Color { RGBA(hex: 0x000000).color }

    /// A colour a room hands over as CSS, and the brand's own when it is none.
    public func color(fromCSS css: String?) -> Color { (RGBA(css: css) ?? brandAccent).color }

    /// One person's own colour: the room's when it gives them one, else the colour of their face.
    public func own(_ peer: RoomPeer) -> RGBA { RGBA(css: peer.accentCSS) ?? own(peer.id) }
    public func own(_ id: String) -> RGBA {
        let ground = FaceInk.grounds[FaceTraits.of(id).ground]
        return isDark ? ground.ringOnDark : ground.ringOnLight
    }
}

/// What the hand-drawn faces are drawn with: the same colours in every app (tools/show-an-ai-as-a-living-face), and a ring
/// bright enough to see beside a picture.
enum FaceInk {
    typealias RGBA = XdiveLookTokens.RGBA
    struct Ground { let light, dark, accent, ringOnDark, ringOnLight: RGBA }
    static let grounds = [
        Ground(light: RGBA(hex: 0xFAE6CF), dark: RGBA(hex: 0x4A3728), accent: RGBA(hex: 0xD97757), ringOnDark: RGBA(hex: 0xFF9D6E), ringOnLight: RGBA(hex: 0xE0713F)),
        Ground(light: RGBA(hex: 0xDCECDF), dark: RGBA(hex: 0x2B4233), accent: RGBA(hex: 0x4F8A5B), ringOnDark: RGBA(hex: 0x63D68A), ringOnLight: RGBA(hex: 0x2F9E57)),
        Ground(light: RGBA(hex: 0xE7E1F7), dark: RGBA(hex: 0x393152), accent: RGBA(hex: 0x6B4F8A), ringOnDark: RGBA(hex: 0xB197FF), ringOnLight: RGBA(hex: 0x7B5BD6)),
        Ground(light: RGBA(hex: 0xDCEBFA), dark: RGBA(hex: 0x283B50), accent: RGBA(hex: 0x3F7F8C), ringOnDark: RGBA(hex: 0x5CC8E6), ringOnLight: RGBA(hex: 0x1F8FB0)),
        Ground(light: RGBA(hex: 0xF8EFC9), dark: RGBA(hex: 0x483F24), accent: RGBA(hex: 0xC9A227), ringOnDark: RGBA(hex: 0xFFD35C), ringOnLight: RGBA(hex: 0xC79600)),
        Ground(light: RGBA(hex: 0xF9DFE5), dark: RGBA(hex: 0x4B2D37), accent: RGBA(hex: 0xB8475A), ringOnDark: RGBA(hex: 0xFF86A3), ringOnLight: RGBA(hex: 0xD94C72)),
    ]
    static let paperOnLight = RGBA(hex: 0xFFFDF8).color, paperOnDark = RGBA(hex: 0xF7F2E8).color
    static let ink = RGBA(hex: 0x1C1917).color
    static let blush = RGBA(hex: 0xE58A8A, alpha: 0.52).color
    static let tongue = RGBA(hex: 0xD96B6B).color
    static let eye = RGBA(hex: 0xFFFFFF).color
}

/// The colours of xDive's sign: three plain cursors (blue, pink, orange) with crisp white borders.
enum SignInk {
    typealias RGBA = XdiveLookTokens.RGBA
    struct Cursor { let hi, mid, deep: Color }
    static let border = RGBA(hex: 0xFFFFFF).color
    static let blue = Cursor(hi: RGBA(hex: 0x68A5FE).color, mid: RGBA(hex: 0x2572FE).color, deep: RGBA(hex: 0x1249C6).color)
    static let pink = Cursor(hi: RGBA(hex: 0xF87AA8).color, mid: RGBA(hex: 0xF23478).color, deep: RGBA(hex: 0xBF1754).color)
    static let orange = Cursor(hi: RGBA(hex: 0xFFB836).color, mid: RGBA(hex: 0xFE8F1C).color, deep: RGBA(hex: 0xDC600D).color)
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
    /// On the phone every size grows with the person's own text size, and is drawn in the look's faces when the app hands
    /// them over. On the watch they are the watch's own small sizes.
    func font(_ role: XdiveTypographyRole, weight: Font.Weight? = nil) -> Font {
        if case let .symbol(size) = role { return Font.system(size: size, weight: weight ?? .semibold) }
        #if os(iOS)
        let (size, style, usual): (CGFloat, Font.TextStyle, Font.Weight) = switch role {
        case .display: (24, .title2, .semibold)
        case .title: (20, .title3, .semibold)
        case .headline: (17, .headline, .semibold)
        case .body, .symbol: (17, .body, .regular)
        case .callout: (15, .subheadline, .medium)
        case .caption: (13, .footnote, .medium)
        case .micro: (11, .caption2, .semibold)
        case .mono: (15, .subheadline, .medium)
        }
        let isTitle = switch role { case .display, .title: true; default: false }
        if case .mono = role { return Font.system(style, design: .monospaced, weight: weight ?? usual) }
        guard let face = faces["\(isTitle ? "display" : "text")-\(Self.name(of: weight ?? usual))"] else { return Font.system(style, weight: weight ?? usual) }
        return Font.custom(face, size: size, relativeTo: style)
        #else
        let (size, usual, design): (CGFloat, Font.Weight, Font.Design) = switch role {
        case .display: (26, .bold, .rounded)
        case .title: (19, .semibold, .rounded)
        case .headline: (15, .semibold, .default)
        case .body, .symbol: (14, .regular, .default)
        case .callout: (13, .medium, .default)
        case .caption: (11, .medium, .default)
        case .micro: (10, .semibold, .rounded)
        case .mono: (12, .medium, .monospaced)
        }
        return Font.system(size: size, weight: weight ?? usual, design: design)
        #endif
    }

    /// The weights an app can hand a face over for.
    static func name(of weight: Font.Weight) -> String {
        switch weight { case .regular: "regular"; case .medium: "medium"; case .bold: "bold"; default: "semibold" }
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
