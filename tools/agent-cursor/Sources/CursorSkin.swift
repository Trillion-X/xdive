// Open-DATA per-actor cursor skins and preset collection loader (zero closed enums!).
// Loads presets from read-data/cursor-collection.json at runtime (with built-in fallbacks if absent),
// so any actor (human, AI, script, raccoon) can pick any preset, compose arbitrary `layers`
// (ring, dot, radial_glow, ax_snap_halo, hold_progress_arc, crosshair, custom paths), or invent
// a custom skin ID without recompiling Swift.
import AppKit
import SwiftUI

/// Open string-backed cursor shape identifier (zero closed enum; unknown strings tolerate cleanly).
struct CursorShapeKind: RawRepresentable, Codable, Equatable, Hashable {
    let rawValue: String
    init(rawValue: String) {
        self.rawValue = rawValue.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }
    init(from decoder: Decoder) throws {
        let single = try decoder.singleValueContainer()
        self.init(rawValue: try single.decode(String.self))
    }
    func encode(to encoder: Encoder) throws {
        var single = encoder.singleValueContainer()
        try single.encode(rawValue)
    }

    static let pointer = CursorShapeKind(rawValue: "pointer")
    static let chevron = CursorShapeKind(rawValue: "chevron")
    static let ring = CursorShapeKind(rawValue: "ring")
    static let orb = CursorShapeKind(rawValue: "orb")
    static let spark = CursorShapeKind(rawValue: "spark")
    static let symbol = CursorShapeKind(rawValue: "symbol")
    static let glyph = CursorShapeKind(rawValue: "glyph")
    static let path = CursorShapeKind(rawValue: "path")
}

/// Open string-backed trail style identifier (zero closed enum).
struct CursorTrailStyle: RawRepresentable, Codable, Equatable, Hashable {
    let rawValue: String
    init(rawValue: String) {
        self.rawValue = rawValue.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }
    init(from decoder: Decoder) throws {
        let single = try decoder.singleValueContainer()
        self.init(rawValue: try single.decode(String.self))
    }
    func encode(to encoder: Encoder) throws {
        var single = encoder.singleValueContainer()
        try single.encode(rawValue)
    }

    static let none = CursorTrailStyle(rawValue: "none")
    static let dots = CursorTrailStyle(rawValue: "dots")
    static let ribbon = CursorTrailStyle(rawValue: "ribbon")
}

/// Open string-backed fill kind identifier (zero closed enum).
struct CursorFillKind: RawRepresentable, Codable, Equatable, Hashable {
    let rawValue: String
    init(rawValue: String) {
        self.rawValue = rawValue.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }
    init(from decoder: Decoder) throws {
        let single = try decoder.singleValueContainer()
        self.init(rawValue: try single.decode(String.self))
    }
    func encode(to encoder: Encoder) throws {
        var single = encoder.singleValueContainer()
        try single.encode(rawValue)
    }

    static let solid = CursorFillKind(rawValue: "solid")
    static let linear = CursorFillKind(rawValue: "linear")
    static let angular = CursorFillKind(rawValue: "angular")
    static let radial = CursorFillKind(rawValue: "radial")
    static let glass = CursorFillKind(rawValue: "glass")
}

/// Composable open-DATA cursor layer descriptor (`ring`, `dot`, `radial_glow`, `ax_snap_halo`,
/// `hold_progress_arc`, `crosshair`, or any custom future layer kind).
struct CursorLayerDescriptor: Equatable, Decodable {
    let kind: String
    let radiusPx: Double?
    let strokeWidthPx: Double?
    let color: String?
    let strokeColor: String?
    let colors: [String]?
    let opacity: Double?
    let paddingPx: Double?
    let cornerRadiusPx: Double?
    let pulseOnFreeze: Bool?

    private enum CodingKeys: String, CodingKey {
        case kind
        case radiusPx = "radius_px"
        case strokeWidthPx = "stroke_width_px"
        case color
        case strokeColor = "stroke_color"
        case colors
        case opacity
        case paddingPx = "padding_px"
        case cornerRadiusPx = "corner_radius_px"
        case pulseOnFreeze = "pulse_on_freeze"
    }
}

/// One normalized [0..1, 0..1] path command or vertex.
enum CursorPathSegment: Equatable, Decodable {
    case moveTo(CGPoint)
    case lineTo(CGPoint)
    case quadTo(control: CGPoint, to: CGPoint)
    case cubicTo(c1: CGPoint, c2: CGPoint, to: CGPoint)
    case close

    private enum CodingKeys: String, CodingKey {
        case cmd, op, x, y, cx, cy, c1x, c1y, c2x, c2y
    }

    init(from decoder: Decoder) throws {
        if var arr = try? decoder.unkeyedContainer() {
            let x = try arr.decode(Double.self)
            let y = try arr.decode(Double.self)
            self = .lineTo(CGPoint(x: x, y: y))
            return
        }
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let rawCmd = (try? c.decodeIfPresent(String.self, forKey: .cmd))
            ?? (try? c.decodeIfPresent(String.self, forKey: .op))
            ?? "L"
        switch rawCmd.uppercased() {
        case "M", "MOVE", "MOVETO":
            let x = try c.decode(Double.self, forKey: .x)
            let y = try c.decode(Double.self, forKey: .y)
            self = .moveTo(CGPoint(x: x, y: y))
        case "Q", "QUAD", "QUADTO":
            let cx = try c.decode(Double.self, forKey: .cx)
            let cy = try c.decode(Double.self, forKey: .cy)
            let x = try c.decode(Double.self, forKey: .x)
            let y = try c.decode(Double.self, forKey: .y)
            self = .quadTo(control: CGPoint(x: cx, y: cy), to: CGPoint(x: x, y: y))
        case "C", "CUBIC", "CUBICTO":
            let c1x = try c.decode(Double.self, forKey: .c1x)
            let c1y = try c.decode(Double.self, forKey: .c1y)
            let c2x = try c.decode(Double.self, forKey: .c2x)
            let c2y = try c.decode(Double.self, forKey: .c2y)
            let x = try c.decode(Double.self, forKey: .x)
            let y = try c.decode(Double.self, forKey: .y)
            self = .cubicTo(c1: CGPoint(x: c1x, y: c1y), c2: CGPoint(x: c2x, y: c2y), to: CGPoint(x: x, y: y))
        case "Z", "CLOSE":
            self = .close
        default:
            let x = try c.decode(Double.self, forKey: .x)
            let y = try c.decode(Double.self, forKey: .y)
            self = .lineTo(CGPoint(x: x, y: y))
        }
    }
}

/// Wire fill spec: accepts either a hex string ("#6366F1"), `"glass"`, or an object.
struct CursorFillSpec: Equatable, Decodable {
    let type: CursorFillKind
    let color: String?
    let colors: [String]?
    let angle: Double?
    let animated: Bool?

    init(type: CursorFillKind, color: String? = nil, colors: [String]? = nil, angle: Double? = nil, animated: Bool? = nil) {
        self.type = type
        self.color = color
        self.colors = colors
        self.angle = angle
        self.animated = animated
    }

    private enum CodingKeys: String, CodingKey {
        case type, color, colors, angle, animated
    }

    init(from decoder: Decoder) throws {
        if let single = try? decoder.singleValueContainer(), let str = try? single.decode(String.self) {
            let trimmed = str.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.lowercased() == "glass" {
                self.type = .glass
                self.color = nil
                self.colors = ["#E0F2FE", "#C4B5FD", "#FBCFE8", "#BAE6FD"]
                self.angle = 30
                self.animated = true
            } else {
                self.type = .solid
                self.color = trimmed
                self.colors = nil
                self.angle = nil
                self.animated = false
            }
            return
        }
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let rawType = try c.decodeIfPresent(CursorFillKind.self, forKey: .type)
        let color = try c.decodeIfPresent(String.self, forKey: .color)
        let colors = try c.decodeIfPresent([String].self, forKey: .colors)
        self.type = rawType ?? ((colors?.count ?? 0) > 1 ? .linear : .solid)
        self.color = color
        self.colors = colors
        self.angle = try c.decodeIfPresent(Double.self, forKey: .angle)
        self.animated = try c.decodeIfPresent(Bool.self, forKey: .animated)
    }
}

/// Partial skin specification sent over JSON or loaded from `read-data/cursor-collection.json`.
struct CursorSkinSpec: Equatable, Decodable {
    var renderer: String?
    var layers: [CursorLayerDescriptor]?
    var opacityByState: [String: Double]?
    var shape: CursorShapeKind?
    var fill: CursorFillSpec?
    var showLabel: Bool?
    var glowColor: String?
    var glowIntensity: Double?
    var strokeColor: String?
    var trailStyle: CursorTrailStyle?
    var scale: Double?
    var symbolName: String?
    var glyph: String?
    var path: [CursorPathSegment]?
    var points: [[Double]]?
    var tip: [Double]?

    private enum CodingKeys: String, CodingKey {
        case renderer, layers
        case opacityByState = "opacity_by_state"
        case shape, fill, showLabel, show_label, glowColor, glow_color
        case glowIntensity, glow_intensity, strokeColor, stroke_color
        case trailStyle, trail_style, scale, symbolName, symbol_name
        case glyph, path, points, tip
    }

    init(
        renderer: String? = nil,
        layers: [CursorLayerDescriptor]? = nil,
        opacityByState: [String: Double]? = nil,
        shape: CursorShapeKind? = nil,
        fill: CursorFillSpec? = nil,
        showLabel: Bool? = nil,
        glowColor: String? = nil,
        glowIntensity: Double? = nil,
        strokeColor: String? = nil,
        trailStyle: CursorTrailStyle? = nil,
        scale: Double? = nil,
        symbolName: String? = nil,
        glyph: String? = nil,
        path: [CursorPathSegment]? = nil,
        points: [[Double]]? = nil,
        tip: [Double]? = nil
    ) {
        self.renderer = renderer
        self.layers = layers
        self.opacityByState = opacityByState
        self.shape = shape
        self.fill = fill
        self.showLabel = showLabel
        self.glowColor = glowColor
        self.glowIntensity = glowIntensity
        self.strokeColor = strokeColor
        self.trailStyle = trailStyle
        self.scale = scale
        self.symbolName = symbolName
        self.glyph = glyph
        self.path = path
        self.points = points
        self.tip = tip
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.renderer = try c.decodeIfPresent(String.self, forKey: .renderer)
        self.layers = try c.decodeIfPresent([CursorLayerDescriptor].self, forKey: .layers)
        self.opacityByState = try c.decodeIfPresent([String: Double].self, forKey: .opacityByState)
        self.shape = try c.decodeIfPresent(CursorShapeKind.self, forKey: .shape)
        self.fill = try c.decodeIfPresent(CursorFillSpec.self, forKey: .fill)
        self.showLabel = try c.decodeIfPresent(Bool.self, forKey: .showLabel)
            ?? c.decodeIfPresent(Bool.self, forKey: .show_label)
        self.glowColor = try c.decodeIfPresent(String.self, forKey: .glowColor)
            ?? c.decodeIfPresent(String.self, forKey: .glow_color)
        self.glowIntensity = try c.decodeIfPresent(Double.self, forKey: .glowIntensity)
            ?? c.decodeIfPresent(Double.self, forKey: .glow_intensity)
        self.strokeColor = try c.decodeIfPresent(String.self, forKey: .strokeColor)
            ?? c.decodeIfPresent(String.self, forKey: .stroke_color)
        self.trailStyle = try c.decodeIfPresent(CursorTrailStyle.self, forKey: .trailStyle)
            ?? c.decodeIfPresent(CursorTrailStyle.self, forKey: .trail_style)
        self.scale = try c.decodeIfPresent(Double.self, forKey: .scale)
        self.symbolName = try c.decodeIfPresent(String.self, forKey: .symbolName)
            ?? c.decodeIfPresent(String.self, forKey: .symbol_name)
        self.glyph = try c.decodeIfPresent(String.self, forKey: .glyph)
        self.path = try c.decodeIfPresent([CursorPathSegment].self, forKey: .path)
        self.points = try c.decodeIfPresent([[Double]].self, forKey: .points)
        self.tip = try c.decodeIfPresent([Double].self, forKey: .tip)
    }

    func merging(_ override: CursorSkinSpec) -> CursorSkinSpec {
        CursorSkinSpec(
            renderer: override.renderer ?? self.renderer,
            layers: override.layers ?? self.layers,
            opacityByState: override.opacityByState ?? self.opacityByState,
            shape: override.shape ?? self.shape,
            fill: override.fill ?? self.fill,
            showLabel: override.showLabel ?? self.showLabel,
            glowColor: override.glowColor ?? self.glowColor,
            glowIntensity: override.glowIntensity ?? self.glowIntensity,
            strokeColor: override.strokeColor ?? self.strokeColor,
            trailStyle: override.trailStyle ?? self.trailStyle,
            scale: override.scale ?? self.scale,
            symbolName: override.symbolName ?? self.symbolName,
            glyph: override.glyph ?? self.glyph,
            path: override.path ?? self.path,
            points: override.points ?? self.points,
            tip: override.tip ?? self.tip
        )
    }
}

/// Concrete, clamped, ready-to-render cursor appearance.
struct ResolvedCursorSkin: Equatable {
    static let minScale: Double = 0.6
    static let maxScale: Double = 2.5
    static let minGlow: Double = 0.0
    static let maxGlow: Double = 2.5

    let renderer: String
    let layers: [CursorLayerDescriptor]
    let opacityByState: [String: Double]
    let shape: CursorShapeKind
    let fillKind: CursorFillKind
    let fillColors: [Color]
    let fillNSColor: NSColor
    let fillAngleDegrees: Double
    let fillAnimated: Bool
    let showLabel: Bool
    let glowColor: Color
    let glowIntensity: Double
    let strokeColor: Color?
    let trailStyle: CursorTrailStyle
    let scale: Double
    let symbolName: String
    let glyph: String
    let pathSegments: [CursorPathSegment]
    let tipAnchor: CGPoint

    static func resolve(spec: CursorSkinSpec?, fallbackTint: CursorTint) -> ResolvedCursorSkin {
        let renderer = spec?.renderer ?? ((spec?.layers?.isEmpty == false) ? "composite_layers" : "sculpted")
        let layers = spec?.layers ?? []
        let opacityByState = spec?.opacityByState ?? [:]
        let shape = spec?.shape ?? .pointer
        let rawScale = spec?.scale ?? 1.0
        let scale = min(max(rawScale, Self.minScale), Self.maxScale)
        let rawGlow = spec?.glowIntensity ?? 1.0
        let glowIntensity = min(max(rawGlow, Self.minGlow), Self.maxGlow)
        let showLabel = spec?.showLabel ?? true
        let trailStyle = spec?.trailStyle ?? .dots

        let fillKind: CursorFillKind
        let fillColors: [Color]
        let fillNSColor: NSColor
        let fillAngleDegrees: Double
        let fillAnimated: Bool

        if let fill = spec?.fill {
            fillKind = fill.type
            fillAngleDegrees = fill.angle ?? 135
            fillAnimated = fill.animated ?? (fill.type == .glass)
            let parsedList = (fill.colors ?? []).compactMap { CursorColorParser.parse($0) }
            if !parsedList.isEmpty {
                fillColors = parsedList.map(\.swiftUI)
                fillNSColor = parsedList[0].nsColor
            } else if let hex = fill.color, let parsed = CursorColorParser.parse(hex) {
                fillColors = [parsed.swiftUI]
                fillNSColor = parsed.nsColor
            } else if fill.type == .glass {
                let glassHexes = ["#E0F2FE", "#C4B5FD", "#FBCFE8", "#BAE6FD"]
                let glassParsed = glassHexes.compactMap { CursorColorParser.parse($0) }
                fillColors = glassParsed.map(\.swiftUI)
                fillNSColor = glassParsed.first?.nsColor ?? NSColor(fallbackTint.color)
            } else {
                fillColors = fallbackTint.gradient ?? [fallbackTint.color]
                fillNSColor = NSColor(fallbackTint.color)
            }
        } else if let grad = fallbackTint.gradient, !grad.isEmpty {
            fillKind = .linear
            fillColors = grad
            fillNSColor = NSColor(fallbackTint.color)
            fillAngleDegrees = 135
            fillAnimated = false
        } else {
            fillKind = .solid
            fillColors = [fallbackTint.color]
            fillNSColor = NSColor(fallbackTint.color)
            fillAngleDegrees = 135
            fillAnimated = false
        }

        let glowColor: Color
        if let hex = spec?.glowColor, let parsed = CursorColorParser.parse(hex) {
            glowColor = parsed.swiftUI
        } else {
            glowColor = fillColors.first ?? fallbackTint.color
        }

        let strokeColor: Color?
        if let hex = spec?.strokeColor, let parsed = CursorColorParser.parse(hex) {
            strokeColor = parsed.swiftUI
        } else {
            strokeColor = nil
        }

        var segments: [CursorPathSegment] = []
        if let rawPath = spec?.path, !rawPath.isEmpty {
            segments = rawPath
        } else if let pts = spec?.points, !pts.isEmpty {
            for (idx, pair) in pts.enumerated() where pair.count >= 2 {
                let pt = CGPoint(x: pair[0], y: pair[1])
                segments.append(idx == 0 ? .moveTo(pt) : .lineTo(pt))
            }
            if segments.count >= 2 {
                segments.append(.close)
            }
        }

        let tipAnchor: CGPoint
        if let tip = spec?.tip, tip.count >= 2 {
            tipAnchor = CGPoint(x: min(max(tip[0], 0), 1), y: min(max(tip[1], 0), 1))
        } else if renderer == "composite_layers" || shape == .ring || shape == .orb || shape == .spark || shape == .symbol || shape == .glyph {
            tipAnchor = CGPoint(x: 0.5, y: 0.5)
        } else {
            tipAnchor = CGPoint(x: 0.14, y: 0.14)
        }

        return ResolvedCursorSkin(
            renderer: renderer,
            layers: layers,
            opacityByState: opacityByState,
            shape: shape,
            fillKind: fillKind,
            fillColors: fillColors,
            fillNSColor: fillNSColor,
            fillAngleDegrees: fillAngleDegrees,
            fillAnimated: fillAnimated,
            showLabel: showLabel,
            glowColor: glowColor,
            glowIntensity: glowIntensity,
            strokeColor: strokeColor,
            trailStyle: trailStyle,
            scale: scale,
            symbolName: spec?.symbolName ?? "cursorarrow",
            glyph: spec?.glyph ?? "✦",
            pathSegments: segments,
            tipAnchor: tipAnchor
        )
    }

    func fillStyle(at time: Double, reduceMotion: Bool) -> AnyShapeStyle {
        let colors = fillColors.isEmpty ? [Color.accentColor] : fillColors
        let animate = fillAnimated && !reduceMotion
        switch fillKind.rawValue {
        case "linear":
            let deg = fillAngleDegrees + (animate ? sin(time * 1.4) * 32.0 : 0)
            let rad = deg * .pi / 180.0
            let dx = cos(rad) * 0.5
            let dy = sin(rad) * 0.5
            return AnyShapeStyle(
                LinearGradient(
                    colors: colors.count > 1 ? colors : [colors[0], colors[0].opacity(0.75)],
                    startPoint: UnitPoint(x: 0.5 - dx, y: 0.5 - dy),
                    endPoint: UnitPoint(x: 0.5 + dx, y: 0.5 + dy)
                )
            )
        case "angular":
            let deg = fillAngleDegrees + (animate ? (time * 80.0).truncatingRemainder(dividingBy: 360.0) : 0)
            let loopColors = colors.count > 1 ? colors : [colors[0], colors[0].opacity(0.6), colors[0]]
            return AnyShapeStyle(
                AngularGradient(colors: loopColors, center: .center, angle: .degrees(deg))
            )
        case "radial":
            let endRadius: CGFloat = animate ? CGFloat(14 + 3 * sin(time * 2.2)) : 14
            return AnyShapeStyle(
                RadialGradient(
                    colors: colors.count > 1 ? colors : [Color.white, colors[0]],
                    center: UnitPoint(x: 0.35, y: 0.32),
                    startRadius: 1,
                    endRadius: endRadius
                )
            )
        case "glass":
            let deg = fillAngleDegrees + (animate ? (time * 55.0).truncatingRemainder(dividingBy: 360.0) : 0)
            let prism = colors.count > 1 ? colors : [Color.cyan.opacity(0.7), Color.purple.opacity(0.65), Color.pink.opacity(0.6), Color.cyan.opacity(0.7)]
            return AnyShapeStyle(
                AngularGradient(
                    colors: prism.map { $0.opacity(0.78) },
                    center: UnitPoint(x: 0.42, y: 0.42),
                    angle: .degrees(deg)
                )
            )
        default:
            return AnyShapeStyle(colors[0])
        }
    }

    var primaryColor: Color {
        fillColors.first ?? glowColor
    }
}

/// Parses `#RGB`, `#RRGGBB`, `#RRGGBBAA` hex strings into SwiftUI + AppKit colours.
enum CursorColorParser {
    struct Parsed {
        let swiftUI: Color
        let nsColor: NSColor
    }

    static func parse(_ raw: String) -> Parsed? {
        var hex = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if hex.hasPrefix("#") { hex.removeFirst() }
        if hex.count == 3 {
            hex = hex.map { "\($0)\($0)" }.joined()
        }
        guard hex.count == 6 || hex.count == 8, let value = UInt64(hex, radix: 16) else {
            return nil
        }
        let r, g, b, a: Double
        if hex.count == 6 {
            r = Double((value >> 16) & 0xFF) / 255.0
            g = Double((value >> 8) & 0xFF) / 255.0
            b = Double(value & 0xFF) / 255.0
            a = 1.0
        } else {
            r = Double((value >> 24) & 0xFF) / 255.0
            g = Double((value >> 16) & 0xFF) / 255.0
            b = Double((value >> 8) & 0xFF) / 255.0
            a = Double(value & 0xFF) / 255.0
        }
        return Parsed(
            swiftUI: Color(red: r, green: g, blue: b, opacity: a),
            nsColor: NSColor(srgbRed: r, green: g, blue: b, alpha: a)
        )
    }
}

/// Runtime collection of named cursor presets loaded from `read-data/cursor-collection.json`.
final class CursorCollection {
    private struct FileFormat: Decodable {
        let defaultPreset: String?
        let presets: [String: CursorSkinSpec]
    }

    let presets: [String: CursorSkinSpec]
    let defaultPreset: String?

    init(presets: [String: CursorSkinSpec], defaultPreset: String?) {
        self.presets = presets
        self.defaultPreset = defaultPreset
    }

    func preset(named name: String) -> CursorSkinSpec? {
        if let exact = presets[name] { return exact }
        let lower = name.lowercased()
        return presets.first(where: { $0.key.lowercased() == lower })?.value
    }

    static func load() -> CursorCollection {
        var merged = builtInDefaults
        var defaultPreset: String? = "xdive-indigo"

        for url in candidateURLs() {
            guard FileManager.default.fileExists(atPath: url.path) else { continue }
            do {
                let data = try Data(contentsOf: url)
                let decoded = try JSONDecoder().decode(FileFormat.self, from: data)
                for (k, v) in decoded.presets {
                    merged[k] = v
                }
                if let dp = decoded.defaultPreset {
                    defaultPreset = dp
                }
                return CursorCollection(presets: merged, defaultPreset: defaultPreset)
            } catch {
                FileHandle.standardError.write(
                    "agent-cursor: could not decode \(url.path): \(error)\n".data(using: .utf8)!
                )
            }
        }
        return CursorCollection(presets: merged, defaultPreset: defaultPreset)
    }

    private static func candidateURLs() -> [URL] {
        var urls: [URL] = []
        if let overridePath = ProcessInfo.processInfo.environment["AGENT_CURSOR_COLLECTION"], !overridePath.isEmpty {
            urls.append(URL(fileURLWithPath: overridePath))
        }
        let exeURL = URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath()
        let exeDir = exeURL.deletingLastPathComponent()
        urls.append(exeDir.deletingLastPathComponent().appendingPathComponent("read-data/cursor-collection.json"))
        urls.append(exeDir.appendingPathComponent("read-data/cursor-collection.json"))
        let cwd = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
        urls.append(cwd.appendingPathComponent("read-data/cursor-collection.json"))
        urls.append(cwd.appendingPathComponent("tools/agent-cursor/read-data/cursor-collection.json"))
        return urls
    }

    private static let builtInDefaults: [String: CursorSkinSpec] = [
        "xdive-indigo": CursorSkinSpec(
            shape: .pointer,
            fill: CursorFillSpec(type: .solid, color: "#6366F1"),
            showLabel: true,
            glowColor: "#818CF8",
            glowIntensity: 1.0,
            trailStyle: .dots,
            scale: 1.0
        ),
        "reticle": CursorSkinSpec(
            renderer: "composite_layers",
            layers: [
                CursorLayerDescriptor(kind: "ring", radiusPx: 18, strokeWidthPx: 2.0, color: "#22D3EE", strokeColor: nil, colors: nil, opacity: 0.85, paddingPx: nil, cornerRadiusPx: nil, pulseOnFreeze: true),
                CursorLayerDescriptor(kind: "dot", radiusPx: 2.5, strokeWidthPx: nil, color: "#FFFFFF", strokeColor: nil, colors: nil, opacity: 0.95, paddingPx: nil, cornerRadiusPx: nil, pulseOnFreeze: false),
            ],
            shape: .ring,
            fill: CursorFillSpec(type: .solid, color: "#22D3EE"),
            showLabel: false,
            glowColor: "#22D3EE",
            glowIntensity: 0.9,
            trailStyle: CursorTrailStyle.none,
            scale: 1.0,
            tip: [0.5, 0.5]
        ),
        "soft_dot": CursorSkinSpec(
            renderer: "composite_layers",
            layers: [
                CursorLayerDescriptor(kind: "dot", radiusPx: 4.5, strokeWidthPx: 1.0, color: "#06B6D4", strokeColor: "#FFFFFF", colors: nil, opacity: 0.85, paddingPx: nil, cornerRadiusPx: nil, pulseOnFreeze: false),
            ],
            shape: .orb,
            fill: CursorFillSpec(type: .solid, color: "#06B6D4"),
            showLabel: false,
            glowColor: "#22D3EE",
            glowIntensity: 0.75,
            trailStyle: CursorTrailStyle.none,
            scale: 0.85,
            tip: [0.5, 0.5]
        ),
        "halo_ring": CursorSkinSpec(
            renderer: "composite_layers",
            layers: [
                CursorLayerDescriptor(kind: "radial_glow", radiusPx: 26, strokeWidthPx: nil, color: nil, strokeColor: nil, colors: ["#E0F2FE", "#C4B5FD", "#BAE6FD"], opacity: 0.45, paddingPx: nil, cornerRadiusPx: nil, pulseOnFreeze: false),
                CursorLayerDescriptor(kind: "ring", radiusPx: 14, strokeWidthPx: 1.5, color: "#FFFFFF", strokeColor: nil, colors: nil, opacity: 0.9, paddingPx: nil, cornerRadiusPx: nil, pulseOnFreeze: false),
            ],
            shape: .ring,
            fill: CursorFillSpec(type: .glass, colors: ["#E0F2FE", "#C4B5FD", "#BAE6FD"], angle: 30, animated: true),
            showLabel: false,
            glowColor: "#A5B4FC",
            glowIntensity: 1.0,
            trailStyle: CursorTrailStyle.none,
            scale: 1.1,
            tip: [0.5, 0.5]
        ),
    ]
}
