// Actor cursor colours. Each known family has a theme colour it takes first: xdive indigo,
// Claude coral red, DeepSeek blue, GPT/Codex purple, WorkBuddy green, Grok a rainbow gradient.
// A cursor falls back to another colour only when its theme colour is already on screen on another
// active cursor. Any actor can override its colour/fill/shape at runtime via `style` or `skin`.
import SwiftUI

struct CursorTint: Equatable {
    /// Stable identity used to tell whether a colour is already taken.
    let id: String
    /// Solid colour for the glow and shadows; the fill too, unless `gradient` is set.
    let color: Color
    /// Multi-colour fill for the pointer and name tag (the rainbow tint).
    let gradient: [Color]?

    static func == (a: CursorTint, b: CursorTint) -> Bool { a.id == b.id }

    /// Fill for the pointer and the name tag.
    var fill: AnyShapeStyle {
        guard let gradient else { return AnyShapeStyle(color) }
        return AnyShapeStyle(LinearGradient(colors: gradient, startPoint: .topLeading, endPoint: .bottomTrailing))
    }

    private static func rgb(_ r: Double, _ g: Double, _ b: Double) -> Color { Color(red: r, green: g, blue: b) }

    static let xdive = CursorTint(id: "xdive", color: rgb(0.39, 0.40, 0.95), gradient: nil)
    static let claude = CursorTint(id: "claude", color: rgb(0.88, 0.42, 0.28), gradient: nil)
    static let deepseek = CursorTint(id: "deepseek", color: rgb(0.30, 0.42, 0.98), gradient: nil)
    static let gpt = CursorTint(id: "gpt", color: rgb(0.56, 0.32, 0.86), gradient: nil)
    static let workbuddy = CursorTint(id: "workbuddy", color: rgb(0.13, 0.64, 0.36), gradient: nil)
    static let rainbow = CursorTint(id: "rainbow", color: rgb(0.70, 0.36, 0.84), gradient: [
        rgb(0.93, 0.27, 0.33), rgb(0.95, 0.55, 0.12), rgb(0.22, 0.70, 0.36), rgb(0.20, 0.52, 0.95), rgb(0.62, 0.34, 0.90),
    ])

    /// Second-choice colours, in order, for a cursor whose theme colour is taken or that has none.
    static let fallbacks: [CursorTint] = [
        CursorTint(id: "teal", color: rgb(0.06, 0.60, 0.62), gradient: nil),
        CursorTint(id: "pink", color: rgb(0.86, 0.30, 0.56), gradient: nil),
        CursorTint(id: "amber", color: rgb(0.86, 0.58, 0.10), gradient: nil),
        CursorTint(id: "sky", color: rgb(0.07, 0.58, 0.84), gradient: nil),
        CursorTint(id: "bronze", color: rgb(0.62, 0.45, 0.30), gradient: nil),
        CursorTint(id: "slate", color: rgb(0.42, 0.48, 0.58), gradient: nil),
    ]

    /// The theme colour of the actor's family, or nil for an actor without one.
    static func theme(for agent: String) -> CursorTint? {
        let name = agent.lowercased()
        if name.contains("xdive") { return .xdive }
        if name.contains("claude") { return .claude }
        if name.contains("deepseek") { return .deepseek }
        if name.contains("gpt") || name.contains("codex") || name.contains("openai") { return .gpt }
        if name.contains("workbuddy") || name.contains("work buddy") { return .workbuddy }
        if name.contains("grok") { return .rainbow }
        return nil
    }

    /// The colour for a new cursor of `agent` while `taken` colours are on other active cursors:
    /// its preferred colour when free, else the first free fallback, else an infinite deterministic
    /// golden-angle HSL colour so unbounded cursor counts stay visually distinct.
    static func assign(agent: String, taken: [CursorTint], cursorId: String? = nil, slot: Int = 0) -> CursorTint {
        let first = preferred(for: agent)
        if !taken.contains(first) { return first }
        let order = fallbacks + [.xdive, .claude, .deepseek, .gpt, .workbuddy]
        if let free = order.first(where: { !taken.contains($0) }) {
            return free
        }
        return infinite(for: cursorId ?? agent, slot: slot)
    }

    /// Construct a tint directly from a `#RRGGBB` hex colour string (e.g. from Rust/Python cursor algebra).
    static func fromHex(_ rawHex: String) -> CursorTint? {
        let trimmed = rawHex.trimmingCharacters(in: .whitespacesAndNewlines)
        let hex = trimmed.hasPrefix("#") ? String(trimmed.dropFirst()) : trimmed
        guard hex.count == 6, let val = UInt32(hex, radix: 16) else { return nil }
        let r = Double((val >> 16) & 0xFF) / 255.0
        let g = Double((val >> 8) & 0xFF) / 255.0
        let b = Double(val & 0xFF) / 255.0
        return CursorTint(id: "hex:\(hex.uppercased())", color: rgb(r, g, b), gradient: nil)
    }

    /// Deterministic infinite colour derived via golden-angle hue spacing (matches Rust infinite_cursor_colour).
    static func infinite(for key: String, slot: Int) -> CursorTint {
        let hash = key.unicodeScalars.reduce(UInt64(1469598103934665603)) { ($0 ^ UInt64($1.value)) &* 1099511628211 }
        let goldenAngle = 137.50776405003785
        let hueDeg = (Double(slot) * goldenAngle + Double(hash % 36000) / 100.0).truncatingRemainder(dividingBy: 360.0)
        let sat = 0.62 + Double((hash >> 16) % 26) / 100.0
        let light = 0.42 + Double((hash >> 24) % 18) / 100.0
        let c = (1.0 - abs(2.0 * light - 1.0)) * sat
        let x = c * (1.0 - abs((hueDeg / 60.0).truncatingRemainder(dividingBy: 2.0) - 1.0))
        let m = light - c / 2.0
        let (r1, g1, b1): (Double, Double, Double) = {
            if hueDeg < 60 { return (c, x, 0) }
            if hueDeg < 120 { return (x, c, 0) }
            if hueDeg < 180 { return (0, c, x) }
            if hueDeg < 240 { return (0, x, c) }
            if hueDeg < 300 { return (x, 0, c) }
            return (c, 0, x)
        }()
        return CursorTint(
            id: "inf:\(key):\(slot)",
            color: rgb(min(1, max(0, r1 + m)), min(1, max(0, g1 + m)), min(1, max(0, b1 + m))),
            gradient: nil
        )
    }

    /// The colour an actor shows when it is alone on screen.
    static func preferred(for agent: String) -> CursorTint {
        if let theme = theme(for: agent) { return theme }
        let hash = agent.unicodeScalars.reduce(0) { ($0 &* 31) &+ Int($1.value) }
        return fallbacks[abs(hash) % fallbacks.count]
    }
}
