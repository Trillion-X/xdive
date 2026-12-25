import Foundation
import SwiftUI

/// One family of parts' numbers and colours: the object named `key` in the rows files.
/// A family adds its own file (`read-data/mac-look/<key>.json`) and its own struct; nothing else changes.
public protocol LookRows: Codable, Sendable {
    static var key: String { get }
}

/// Motion every family shares. Rows: `read-data/mac-look/motion.json`.
public struct MotionRows: LookRows {
    public static var key: String { "motion" }
    /// Duration used instead of every spring or curve when Reduce Motion is on.
    public var reducedSeconds: Double

    public init(reducedSeconds: Double) {
        self.reducedSeconds = reducedSeconds
    }
}

/// The numbers and colours of one Mac app's shared parts, read from rows of data.
///
/// Rows: the folder of base family files (`read-data/mac-look/*.json`) first, then the app's own rows file over them.
/// Objects merge key by key, unless an app object has `"replace": true`, which swaps the whole object.
/// Colours: `{ "light": "...", "dark": "..." }`, or one string for both. Each side is `#RRGGBB`, `#RRGGBBAA`,
/// `gray:0.21`, or a key of `screen-look-palette.json`; any side may end in `@opacity`.
/// Parts read it from the SwiftUI environment (`\.macLook`). The app sets `MacLook.current` once at start.
public struct MacLook: Sendable {
    public let palette: LookPalette
    private let families: [String: Data]
    private let cache = RowCache()

    private static var stored: MacLook?
    private static var searchPlaces: [URL] = []

    /// The look. Nobody has to start it: when it is first read and no look is set, it loads from the first place that has
    /// rows. Places: the ones `start(searching:)` gave, then the main bundle, then the bundles beside this module (`swift test`
    /// puts an app's resources there). A look set later, by a start or an assignment, always wins. Nothing found stops the
    /// process and names every place it looked at.
    public static var current: MacLook {
        get {
            if let stored { return stored }
            do {
                let found = try load(from: searchPlaces + bundledPlaces())
                stored = found
                return found
            } catch {
                fatalError("MacLook.current: \(error)")
            }
        }
        set { stored = newValue }
    }

    /// The places the look is searched in at first use, before the main bundle and the bundles beside this module.
    public static func start(searching places: [URL]) {
        searchPlaces = places
    }

    /// The first place that has a `mac-look` folder (the base rows) and a `screen-look-palette.json` beside it or in `Tokens/`.
    /// The app's own rows are the `mac-look-app` folder of the same place, when it has one.
    static func load(from places: [URL]) throws -> MacLook {
        for place in places {
            let base = place.appendingPathComponent("mac-look", isDirectory: true)
            let palette = [place, place.appendingPathComponent("Tokens", isDirectory: true)]
                .map { $0.appendingPathComponent("screen-look-palette.json") }
                .first { FileManager.default.fileExists(atPath: $0.path) }
            guard let palette, isDirectory(base) else { continue }
            let own = place.appendingPathComponent("mac-look-app", isDirectory: true)
            return try load(palette: palette, folders: isDirectory(own) ? [base, own] : [base])
        }
        throw MacLookError.notFound(places.map(\.path))
    }

    /// A file the app brought along, in the first of those places that has it: installed, from its build folder or in a test.
    public static func bundledFile(_ name: String) -> URL? {
        (searchPlaces + bundledPlaces()).map { $0.appendingPathComponent(name) }.first { FileManager.default.fileExists(atPath: $0.path) }
    }

    /// The main bundle, then the bundle of this module and every `.bundle` beside it.
    static func bundledPlaces() -> [URL] {
        var places: [URL] = []
        if let main = Bundle.main.resourceURL { places.append(main) }
        places += besidePlaces(of: Bundle(for: MacLookBundleAnchor.self))
        return places
    }

    /// The bundle's own resources, then each `.bundle` among them (a packaged app keeps its own there), inside the bundle's
    /// folder and beside it (a plain executable's bundle is its own folder, so its resource bundles sit in that folder).
    /// Each `.bundle` comes with its resources.
    static func besidePlaces(of host: Bundle) -> [URL] {
        var places: [URL] = []
        if let own = host.resourceURL { places.append(own) }
        var seen = Set<String>()
        for folder in [host.resourceURL, host.bundleURL, host.bundleURL.deletingLastPathComponent()].compactMap({ $0 }) {
            let items = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
            for item in items.sorted(by: { $0.path < $1.path }) where item.pathExtension == "bundle" && seen.insert(item.path).inserted {
                if let inner = Bundle(url: item)?.resourceURL { places.append(inner) }
                places.append(item)
            }
        }
        return places
    }

    private static func isDirectory(_ url: URL) -> Bool {
        var directory: ObjCBool = false
        return FileManager.default.fileExists(atPath: url.path, isDirectory: &directory) && directory.boolValue
    }

    /// Loads the palette, then every rows folder in order; a later folder's family files merge over an earlier one's.
    /// A family's key is its file name without `.json`, and the file holds that family's object directly. No colour
    /// is checked here; `check(_:)` and `rows(_:)` check the families they read, so a wrong row names its key, path and text.
    public static func load(palette paletteURL: URL, rows folders: URL...) throws -> MacLook {
        try load(palette: paletteURL, folders: folders)
    }

    static func load(palette paletteURL: URL, folders: [URL]) throws -> MacLook {
        let palette = try decodePalette(paletteURL)
        var merged: [String: [String: Any]] = [:]
        for folder in folders {
            let files = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
                .filter { $0.pathExtension == "json" }
                .sorted { $0.path < $1.path }
            for url in files {
                let key = url.deletingPathExtension().lastPathComponent
                merged[key] = mergeObjects(merged[key] ?? [:], try jsonObject(url))
            }
        }
        var encoded: [String: Data] = [:]
        for (key, object) in merged {
            encoded[key] = try JSONSerialization.data(withJSONObject: object)
        }
        return MacLook(palette: palette, families: encoded)
    }

    /// The rows of one family. Decoded once and kept. Rows that are missing or wrong stop the app with the key, the path and the reason.
    public func rows<T: LookRows>(_ type: T.Type = T.self) -> T {
        do {
            return try decodeRows(type)
        } catch {
            fatalError("MacLook: \(error)")
        }
    }

    /// Decodes these families and checks every colour in them, so a wrong row is found at start or in a test, not on screen.
    public func check(_ families: any LookRows.Type...) throws {
        for family in families {
            _ = try decodeRows(family)
        }
    }

    /// The SwiftUI colour of one row side in one colour scheme. `check(_:)` has checked the rows that read it.
    public func colour(_ pair: LookColour, scheme: ColorScheme) -> Color {
        let dark = scheme == .dark
        return (try? palette.colour(dark ? pair.dark : pair.light, dark: dark)) ?? .clear
    }

    private func decodeRows<T: LookRows>(_ type: T.Type) throws -> T {
        if let kept = cache.value(for: T.key) as? T {
            return kept
        }
        guard let data = families[T.key] else {
            throw MacLookError.rows("\"\(T.key)\" has no rows; one of the rows folders must have a file for it")
        }
        let value: T
        do {
            value = try JSONDecoder().decode(T.self, from: data)
        } catch let error as DecodingError {
            throw MacLookError.rows("\"\(T.key)\": \(describe(error))")
        }
        try checkColours(value, path: T.key, palette: palette)
        cache.set(value, for: T.key)
        return value
    }

    private static func decodePalette(_ url: URL) throws -> LookPalette {
        struct PaletteFile: Decodable { let palette: [String: LookPalette.Entry] }
        guard let data = try? Data(contentsOf: url) else {
            throw MacLookError.file(url.path, "cannot be read")
        }
        do {
            return LookPalette(entries: try JSONDecoder().decode(PaletteFile.self, from: data).palette)
        } catch {
            throw MacLookError.file(url.path, "has no readable \"palette\" object (\(error))")
        }
    }

    private static func jsonObject(_ url: URL) throws -> [String: Any] {
        guard let data = try? Data(contentsOf: url) else {
            throw MacLookError.file(url.path, "cannot be read")
        }
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw MacLookError.file(url.path, "is not a JSON object")
        }
        return object
    }

    /// Objects merge key by key. An object with `"replace": true` replaces the base object instead, which a
    /// one-of-several value (a motion: spring, fade or curve) needs.
    private static func mergeObjects(_ base: [String: Any], _ over: [String: Any]) -> [String: Any] {
        // The marker is removed here, so a one-of-several value (an AnimationLook) decodes from exactly one key.
        var out = over["replace"] as? Bool == true ? [:] : base
        for (key, value) in over where key != "replace" {
            if let upper = value as? [String: Any] {
                out[key] = mergeObjects(out[key] as? [String: Any] ?? [:], upper)
            } else {
                out[key] = value
            }
        }
        out.removeValue(forKey: "replace")
        return out
    }

    private func describe(_ error: DecodingError) -> String {
        let context: DecodingError.Context
        switch error {
        case .keyNotFound(_, let found), .typeMismatch(_, let found), .valueNotFound(_, let found), .dataCorrupted(let found):
            context = found
        @unknown default:
            return "\(error)"
        }
        let path = context.codingPath.map(\.stringValue).joined(separator: ".")
        return "\(path.isEmpty ? "top level" : path): \(context.debugDescription)"
    }

    private func checkColours(_ value: Any, path: String, palette: LookPalette) throws {
        if let pair = value as? LookColour {
            for (side, text) in [("light", pair.light), ("dark", pair.dark)] {
                do {
                    _ = try palette.colour(text, dark: side == "dark")
                } catch {
                    throw MacLookError.colour(path: "\(path).\(side)", text: text, reason: "\(error)")
                }
            }
            return
        }
        let mirror = Mirror(reflecting: value)
        if mirror.displayStyle == .optional {
            if let child = mirror.children.first { try checkColours(child.value, path: path, palette: palette) }
            return
        }
        for child in mirror.children {
            let step = child.label.map { "\(path)\($0.isEmpty ? "" : ".")\($0)" } ?? "\(path)[]"
            try checkColours(child.value, path: step, palette: palette)
        }
    }

    private init(palette: LookPalette, families: [String: Data]) {
        self.palette = palette
        self.families = families
    }
}

/// Decoded family rows, kept once per look. A lock makes it safe to read from any thread.
private final class RowCache: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String: any LookRows] = [:]

    func value(for key: String) -> (any LookRows)? {
        lock.lock()
        defer { lock.unlock() }
        return values[key]
    }

    func set(_ value: any LookRows, for key: String) {
        lock.lock()
        defer { lock.unlock() }
        values[key] = value
    }
}

/// A class in this module, so `Bundle(for:)` finds the bundle the look's code sits in.
private final class MacLookBundleAnchor {}

public enum MacLookError: Error, CustomStringConvertible {
    case file(String, String)
    case rows(String)
    case colour(path: String, text: String, reason: String)
    case notFound([String])

    public var description: String {
        switch self {
        case .notFound(let places):
            return "no look rows were found. Looked in: \(places.joined(separator: ", ")). A place needs a mac-look folder and screen-look-palette.json."
        case .file(let path, let problem):
            return "\(path) \(problem)."
        case .rows(let problem):
            return "rows: \(problem)."
        case .colour(let path, let text, let reason):
            return "colour \"\(text)\" at \(path) is wrong: \(reason)."
        }
    }
}

public enum LookColourError: Error, CustomStringConvertible {
    case badHex(String)
    case badGray(String)
    case badOpacity(String)
    case unknownKey(String)

    public var description: String {
        switch self {
        case .badHex(let text): return "not #RRGGBB or #RRGGBBAA"
        case .badGray(let text): return "gray: needs a number from 0 to 1, as in gray:0.21"
        case .badOpacity(let text): return "the part after @ is not a number from 0 to 1"
        case .unknownKey(let key): return "\"\(key)\" is not a key of screen-look-palette.json"
        }
    }
}

// A side is one of: `#RRGGBB` or `#RRGGBBAA`; `gray:0.21` (the same grey as Color(white:)); or a palette key.
// Any side may end in `@opacity`.

/// Palette keys from `screen-look-palette.json`, one entry per key with a light and a dark side.
public struct LookPalette: Codable, Sendable, Equatable {
    public struct Entry: Codable, Sendable, Equatable {
        public var light: String
        public var dark: String
        public var lightAlpha: Double
        public var darkAlpha: Double

        enum CodingKeys: String, CodingKey {
            case light, dark
            case lightAlpha = "light_alpha"
            case darkAlpha = "dark_alpha"
        }

        public init(from decoder: Decoder) throws {
            let keyed = try decoder.container(keyedBy: CodingKeys.self)
            light = try keyed.decode(String.self, forKey: .light)
            dark = try keyed.decode(String.self, forKey: .dark)
            lightAlpha = try keyed.decodeIfPresent(Double.self, forKey: .lightAlpha) ?? 1
            darkAlpha = try keyed.decodeIfPresent(Double.self, forKey: .darkAlpha) ?? 1
        }
    }

    public var entries: [String: Entry]

    public init(entries: [String: Entry]) { self.entries = entries }

    public init(from decoder: Decoder) throws {
        entries = try decoder.singleValueContainer().decode([String: Entry].self)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(entries)
    }

    /// One side of a colour row. A key uses the palette's value for that side; `@x` replaces the alpha.
    func colour(_ text: String, dark: Bool) throws -> Color {
        let pieces = text.split(separator: "@", maxSplits: 1, omittingEmptySubsequences: false)
        var opacity: Double?
        if pieces.count == 2 {
            guard let value = Double(pieces[1]), (0...1).contains(value) else {
                throw LookColourError.badOpacity(text)
            }
            opacity = value
        }
        let base = String(pieces[0])
        if base.hasPrefix("gray:") {
            guard let value = Double(base.dropFirst(5)), (0...1).contains(value) else {
                throw LookColourError.badGray(text)
            }
            return Color(white: value, opacity: opacity ?? 1)
        }
        if base.hasPrefix("#") {
            let digits = base.dropFirst()
            guard digits.count == 6 || digits.count == 8, let value = UInt64(digits, radix: 16) else {
                throw LookColourError.badHex(text)
            }
            if digits.count == 6 {
                return Self.color(hex: value, alphaByte: 255, opacity: opacity)
            }
            return Self.color(hex: value >> 8, alphaByte: value & 0xFF, opacity: opacity)
        }
        guard let entry = entries[base] else { throw LookColourError.unknownKey(base) }
        let hex = dark ? entry.dark : entry.light
        let alpha = dark ? entry.darkAlpha : entry.lightAlpha
        guard hex.hasPrefix("#"), hex.count == 7, let value = UInt64(hex.dropFirst(), radix: 16) else {
            throw LookColourError.badHex(text)
        }
        return Self.color(hex: value, alphaByte: nil, opacity: opacity ?? alpha)
    }

    private static func color(hex: UInt64, alphaByte: UInt64?, opacity: Double?) -> Color {
        let red = Double((hex >> 16) & 0xFF) / 255
        let green = Double((hex >> 8) & 0xFF) / 255
        let blue = Double(hex & 0xFF) / 255
        let alpha = opacity ?? (alphaByte.map { Double($0) / 255 } ?? 1)
        return Color(.sRGB, red: red, green: green, blue: blue, opacity: alpha)
    }
}

/// A colour in a row: one string for both schemes, or a light and a dark string.
public struct LookColour: Codable, Sendable, Equatable {
    public var light: String
    public var dark: String

    public init(light: String, dark: String) {
        self.light = light
        self.dark = dark
    }

    public init(both text: String) {
        self.init(light: text, dark: text)
    }

    public init(from decoder: Decoder) throws {
        if let single = try? decoder.singleValueContainer().decode(String.self) {
            self.init(both: single)
            return
        }
        let keyed = try decoder.container(keyedBy: CodingKeys.self)
        self.init(light: try keyed.decode(String.self, forKey: .light), dark: try keyed.decode(String.self, forKey: .dark))
    }

    enum CodingKeys: String, CodingKey { case light, dark }
}

/// A value that changes with state. `rest` is always there; `hover` and `pressed` fall back to `rest`.
/// Written as the value alone (the rest state), or as `{ "rest": ..., "hover": ..., "pressed": ... }`.
public struct Stated<Value: Codable & Sendable & Equatable>: Codable, Sendable, Equatable {
    public var rest: Value
    public var hover: Value?
    public var pressed: Value?

    public init(rest: Value, hover: Value? = nil, pressed: Value? = nil) {
        self.rest = rest
        self.hover = hover
        self.pressed = pressed
    }

    public init(from decoder: Decoder) throws {
        if let keyed = try? decoder.container(keyedBy: Keys.self), keyed.contains(.rest) {
            rest = try keyed.decode(Value.self, forKey: .rest)
            hover = try keyed.decodeIfPresent(Value.self, forKey: .hover)
            pressed = try keyed.decodeIfPresent(Value.self, forKey: .pressed)
        } else {
            rest = try Value(from: decoder)
            hover = nil
            pressed = nil
        }
    }

    public func encode(to encoder: Encoder) throws {
        var keyed = encoder.container(keyedBy: Keys.self)
        try keyed.encode(rest, forKey: .rest)
        try keyed.encodeIfPresent(hover, forKey: .hover)
        try keyed.encodeIfPresent(pressed, forKey: .pressed)
    }

    /// Pressed wins over hover, and hover over rest.
    public func value(hovered: Bool, pressed isPressed: Bool) -> Value {
        if isPressed, let pressed { return pressed }
        if hovered, let hover { return hover }
        return rest
    }

    enum Keys: String, CodingKey { case rest, hover, pressed }
}

/// A shadow's blur radius and vertical offset, in points.
public struct ShadowLook: Codable, Sendable, Equatable {
    public var radius: Double
    public var y: Double

    public init(radius: Double, y: Double) {
        self.radius = radius
        self.y = y
    }
}

/// Two sizes that a part scales by: one for text, one for icons.
public struct TextAndIcon: Codable, Sendable, Equatable {
    public var text: Double
    public var icon: Double

    public init(text: Double, icon: Double) {
        self.text = text
        self.icon = icon
    }
}

/// One motion. `spring` is a spring, `easeOut` a plain fade, `curve` a cubic-bezier over `seconds`.
public enum AnimationLook: Codable, Sendable, Equatable {
    case spring(response: Double, damping: Double)
    case easeOut(seconds: Double)
    case curve(x1: Double, y1: Double, x2: Double, y2: Double, seconds: Double)

    /// Reduce Motion turns every motion into a short fade of `reducedSeconds`.
    public func animation(reduceMotion: Bool = false, reducedSeconds: Double = 0.15) -> Animation {
        if reduceMotion { return .easeOut(duration: reducedSeconds) }
        switch self {
        case .spring(let response, let damping):
            return .spring(response: response, dampingFraction: damping)
        case .easeOut(let seconds):
            return .easeOut(duration: seconds)
        case .curve(let x1, let y1, let x2, let y2, let seconds):
            return .timingCurve(x1, y1, x2, y2, duration: seconds)
        }
    }

    /// How long it takes. For a spring: until it looks still.
    public var seconds: Double {
        switch self {
        case .spring(let response, _): return response * 2
        case .easeOut(let seconds), .curve(_, _, _, _, let seconds): return seconds
        }
    }
}

private struct MacLookKey: EnvironmentKey {
    static var defaultValue: MacLook { MacLook.current }
}

public extension EnvironmentValues {
    /// The app's look. Parts read it here; tests set it with `.environment(\.macLook, look)`.
    var macLook: MacLook {
        get { self[MacLookKey.self] }
        set { self[MacLookKey.self] = newValue }
    }
}
