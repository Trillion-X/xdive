import SwiftUI

/// A light and dark value of one number.
public struct SchemeNumber: Codable, Sendable, Equatable {
    public var light: Double
    public var dark: Double


    public func value(_ scheme: ColorScheme) -> Double { scheme == .dark ? dark : light }
}

/// The outline of a pill. Absent in the rows means the pill has none.
public struct PillStrokeRows: Codable, Sendable, Equatable {
    /// Opacity of the tone in the outline, per scheme.
    public var opacity: SchemeNumber
    public var width: Double
}

/// The status pill. Row path: `pill`.
public struct PillLook: LookRows {
    public static var key: String { "pill" }

    public var height: Double
    public var fontSize: Double
    public var fontWeight: String
    public var symbolSize: Double
    public var symbolWeight: String
    public var horizontalPadding: Double
    public var gap: Double
    public var cornerRadius: Double
    /// Opacity of the tone in the fill when the caller gives no fill, per scheme.
    public var fillOpacity: SchemeNumber
    /// Nil draws no outline.
    public var stroke: PillStrokeRows?
}

/// A short status or confirmation label in a tinted capsule-like shape. `tone` colours the words; `fill` overrides the tinted fill.
public struct StatusPill: View {
    public let text: String
    public var symbol: String?
    public var tone: Color
    public var fill: Color?

    @Environment(\.macLook) private var look
    @Environment(\.colorScheme) private var scheme

    public init(_ text: String, symbol: String? = nil, tone: Color, fill: Color? = nil) {
        self.text = text
        self.symbol = symbol
        self.tone = tone
        self.fill = fill
    }

    public var body: some View {
        let rows = look.rows(PillLook.self)
        let shape = RoundedRectangle(cornerRadius: CGFloat(rows.cornerRadius), style: .continuous)
        HStack(spacing: CGFloat(rows.gap)) {
            if let symbol {
                Image(systemName: symbol)
                    .font(.system(size: CGFloat(rows.symbolSize), weight: .named(rows.symbolWeight)))
            }
            Text(text)
                .font(.system(size: CGFloat(rows.fontSize), weight: .named(rows.fontWeight)))
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
        }
        .foregroundStyle(tone)
        .padding(.horizontal, CGFloat(rows.horizontalPadding))
        .frame(height: CGFloat(rows.height))
        .background(shape.fill(fill ?? tone.opacity(rows.fillOpacity.value(scheme))))
        .overlay {
            if let stroke = rows.stroke {
                shape.strokeBorder(tone.opacity(stroke.opacity.value(scheme)), lineWidth: CGFloat(stroke.width))
            }
        }
        .fixedSize(horizontal: true, vertical: false)
    }
}
