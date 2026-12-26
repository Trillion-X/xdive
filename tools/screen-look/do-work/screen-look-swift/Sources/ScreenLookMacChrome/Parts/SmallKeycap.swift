import SwiftUI

/// A key cap that shows a key name. `lit` draws it as on; `raised` draws the tactile raised look instead of the flat one, and `lit` holds it down.
/// `size`: how many times as big a raised one is, for a stage.
public struct Keycap: View {
    public let text: String
    public var lit: Bool
    public var raised: Bool
    public var size: CGFloat
    /// Single-line shortcuts use the height of Esc even for one sign or letter.
    public var compact: Bool

    @Environment(\.macLook) private var look
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    public init(text: String, lit: Bool = false, raised: Bool = false, size: CGFloat = 1, compact: Bool = false) {
        self.text = text
        self.lit = lit
        self.raised = raised
        self.size = size
        self.compact = compact
    }

    public var body: some View {
        let rows = look.rows(SmallLook.self).keycap
        let cornerRadius = CGFloat(rows.cornerRadius)
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        let sideRows = lit ? rows.lit : nil
        if raised, let face = rows.raised {
            // "⌃ control" is a sign and its word, "Esc Esc" is not.
            let parts = text.split(separator: " ", maxSplits: 1).map(String.init)
            let word = parts.count == 2 && parts[0].count == 1 && !parts[0].allSatisfy { $0.isLetter || $0.isNumber } ? face.word : nil
            // Every key of a keyboard is as high as the one beside it, so a letter by itself is, too.
            let isLetter = word == nil && text.count == 1, like = isLetter && !compact ? face.word : word
            let height = like?.minHeight ?? face.minHeight
            let least = CGSize(width: isLetter ? height : like?.minWidth ?? face.minWidth, height: height)
            let design: Font.Design = face.rounded ? .rounded : .default
            VStack(alignment: .trailing, spacing: word.map { CGFloat($0.gap) * size }) {
                Text(word == nil ? text : parts[0])
                if let word { Text(parts[1]).font(.system(size: CGFloat(word.fontSize) * size, weight: .named(word.fontWeight), design: design)) }
            }
            .font(.system(size: CGFloat(face.fontSize) * size, weight: .named(face.fontWeight), design: design))
            .foregroundStyle(look.colour(lit ? rows.lit.text : face.text, scheme: scheme))
            .padding(.horizontal, CGFloat(word?.horizontalPadding ?? face.horizontalPadding) * size)
            .frame(minWidth: least.width * size, minHeight: least.height * size, alignment: word == nil ? .center : .trailing)
            .background(TactileButtonFace(pressed: lit, cornerRadius: (like.map { CGFloat($0.cornerRadius) } ?? cornerRadius) * size))
            .offset(y: lit ? CGFloat(face.sinks ?? 0) * size : 0)
            .animation(face.motion?.animation(reduceMotion: reduceMotion), value: lit)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(text)
        } else {
            Text(text)
                .font(.system(size: CGFloat(rows.fontSize), weight: .named(rows.fontWeight)).monospacedDigit())
                .foregroundStyle(look.colour(sideRows?.text ?? rows.text, scheme: scheme))
                .padding(.horizontal, CGFloat(rows.horizontalPadding))
                .frame(height: rows.height.map { CGFloat($0) })
                .background(shape.fill(look.colour(sideRows?.fill ?? rows.fill, scheme: scheme)))
                .overlay(
                    shape.stroke(
                        look.colour(sideRows?.stroke ?? rows.stroke, scheme: scheme),
                        lineWidth: CGFloat(sideRows?.strokeWidth ?? rows.strokeWidth)
                    )
                )
                .accessibilityLabel(text)
        }
    }
}
