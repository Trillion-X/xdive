import SwiftUI

/// Family `empty-place`: `read-data/mac-look/empty-place.json`.
public struct EmptyPlaceLook: LookRows {
    public static var key: String { "empty-place" }

    public var symbolSize: Double
    public var symbolWeight: String
    public var thingGap, lineSize: Double
    public var lineWeight: String
    public var buttonGap, wide, around: Double
    public var ink, symbolInk: LookColour
}

/// A place with nothing in it yet, or one that could not be filled: the thing it is about, one line, and the button that fills it or tries again.
public struct EmptyPlace<Thing: View>: View {
    private let line: String, press: String?, isBusy: Bool, fill: () -> Void, thing: Thing

    @Environment(\.macLook) private var look
    @Environment(\.colorScheme) private var scheme

    /// - Parameters:
    ///   - press: What the button says. Nil: there is nothing to press here.
    ///   - thing: A picture of what would be here, or the real thing.
    public init(_ line: String, press: String? = nil, isBusy: Bool = false, fill: @escaping () -> Void = {}, @ViewBuilder thing: () -> Thing) {
        (self.line, self.press, self.isBusy, self.fill, self.thing) = (line, press, isBusy, fill, thing())
    }

    public var body: some View {
        let rows = look.rows(EmptyPlaceLook.self)
        VStack(spacing: 0) {
            thing.font(.system(size: rows.symbolSize, weight: .named(rows.symbolWeight))).foregroundStyle(look.colour(rows.symbolInk, scheme: scheme))
                .padding(.bottom, rows.thingGap).accessibilityHidden(true)
            Text(line).font(.system(size: rows.lineSize, weight: .named(rows.lineWeight))).foregroundStyle(look.colour(rows.ink, scheme: scheme))
                .multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true).frame(maxWidth: rows.wide)
            if let press { IconButton(name: press, title: press, variant: .primary, size: .big, isBusy: isBusy, action: fill).padding(.top, rows.buttonGap) }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, rows.around)
    }
}

public extension EmptyPlace where Thing == Image {
    init(_ line: String, symbol: String, press: String? = nil, isBusy: Bool = false, fill: @escaping () -> Void = {}) {
        self.init(line, press: press, isBusy: isBusy, fill: fill) { Image(systemName: symbol) }
    }
}
