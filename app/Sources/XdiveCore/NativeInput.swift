/// The permitted primitive, independent of the display text used in a confirmation.
public struct NativeInput: Codable, Equatable, Sendable {
    let kind: String
    let x, y, x2, y2, dx, dy: Int?
    let combo, text: String?

    public func command(in view: Mapping) -> Command? {
        if kind == "key", let combo, let keys = Keys.parseCombo(combo) { return .press(keys: keys) }
        if kind == "text", let text, !text.isEmpty, text.count <= CommandParser.maxTypeChars { return .type(text: text) }
        func inside(_ x: Int, _ y: Int) -> Bool {
            (0..<view.shotW).contains(x) && (0..<view.shotH).contains(y)
        }
        guard let x, let y, inside(x, y) else { return nil }
        switch kind {
        case "move": return .move(x: x, y: y)
        case "click": return .click(x: x, y: y, button: .left, count: 1)
        case "drag":
            guard let x2, let y2, inside(x2, y2) else { return nil }
            return .drag(x1: x, y1: y, x2: x2, y2: y2)
        case "scroll":
            guard let dx, let dy else { return nil }
            return .scroll(x: x, y: y, dx: dx, dy: dy)
        default: return nil
        }
    }
}
