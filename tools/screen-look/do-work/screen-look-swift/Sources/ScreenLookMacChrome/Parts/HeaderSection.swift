import SwiftUI

/// The section header's words. Rows: `read-data/mac-look/header.json`.
public struct HeaderLook: LookRows {
    public static var key: String { "header" }

    public var text: PartTextLook

    public init(text: PartTextLook) {
        self.text = text
    }
}

/// A section's name, with an optional control at its end.
public struct SectionHeader: View {
    public var text: String
    public var trailing: AnyView?

    @Environment(\.macLook) private var look
    @Environment(\.colorScheme) private var scheme

    public init(text: String, trailing: AnyView? = nil) {
        self.text = text
        self.trailing = trailing
    }

    public var body: some View {
        let rows = look.rows(HeaderLook.self).text
        HStack {
            Text(text)
                .font(.system(size: CGFloat(rows.size), weight: rows.weight.value))
                .foregroundStyle(look.colour(rows.colour, scheme: scheme))
            Spacer()
            if let trailing {
                trailing
            }
        }
    }
}
