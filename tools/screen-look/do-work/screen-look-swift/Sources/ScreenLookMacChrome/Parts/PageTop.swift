import SwiftUI

/// Family `page-top`: `read-data/mac-look/page-top.json`.
public struct PageTopLook: LookRows {
    public static var key: String { "page-top" }

    public var symbolSize: Double
    public var symbolWeight: String
    public var gap, titleSize, top, bottom: Double
    public var ink: LookColour
}

/// The top of a page: what it is about, standing free, and its name. Nothing under it: what a page needs explained belongs where it is used.
public struct PageTop<Mark: View>: View {
    private let title: String, mark: Mark

    @Environment(\.macLook) private var look
    @Environment(\.colorScheme) private var scheme

    /// `mark`: a logo or a picture in the place of the symbol.
    public init(_ title: String, @ViewBuilder mark: () -> Mark) { (self.title, self.mark) = (title, mark()) }

    public var body: some View {
        let rows = look.rows(PageTopLook.self)
        VStack(spacing: rows.gap) {
            mark.accessibilityHidden(true)
            Text(title).font(look.rows(BigQuestionLook.self).titleFont(rows.titleSize)).multilineTextAlignment(.center).accessibilityAddTraits(.isHeader)
        }
        .foregroundStyle(look.colour(rows.ink, scheme: scheme))
        .frame(maxWidth: .infinity)
        .padding(EdgeInsets(top: rows.top, leading: 0, bottom: rows.bottom, trailing: 0))
    }
}

public extension PageTop where Mark == PageSymbol {
    init(_ title: String, symbol: String) { self.init(title) { PageSymbol(symbol: symbol) } }
}

public struct PageSymbol: View {
    let symbol: String

    @Environment(\.macLook) private var look

    public var body: some View {
        let rows = look.rows(PageTopLook.self)
        Image(systemName: symbol).font(.system(size: rows.symbolSize, weight: .named(rows.symbolWeight)))
    }
}
