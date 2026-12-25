import SwiftUI

/// Family `empty-place`: `read-data/mac-look/empty-place.json`.
public struct EmptyPlaceLook: LookRows {
    public static var key: String { "empty-place" }

    public struct Size: Codable, Sendable { public var symbolSize, thingGap, lineSize, buttonGap, wide, around: Double }
    public struct Sizes: Codable, Sendable { public var page, small: Size }

    public var sizes: Sizes
    public var symbolWeight, lineWeight: String
    public var ink, symbolInk: LookColour
}

/// A place with nothing in it yet, or one that could not be filled: the thing it is about, one line, and the button that fills it or tries again.
/// The button does what fills the place, so afterwards something is there. In a popover or a small card it is `isSmall`: closer, with a quiet button.
public struct EmptyPlace<Thing: View>: View {
    private let line: String, press: String?, isBusy, isSmall: Bool, fill: () -> Void, thing: Thing

    @Environment(\.macLook) private var look
    @Environment(\.colorScheme) private var scheme

    /// - Parameters:
    ///   - press: What the button says. Nil: there is nothing to press here.
    ///   - thing: A picture of what would be here, or the real thing.
    public init(_ line: String, press: String? = nil, isBusy: Bool = false, isSmall: Bool = false, fill: @escaping () -> Void = {}, @ViewBuilder thing: () -> Thing) {
        (self.line, self.press, self.isBusy, self.isSmall, self.fill, self.thing) = (line, press, isBusy, isSmall, fill, thing())
    }

    public var body: some View {
        let rows = look.rows(EmptyPlaceLook.self), size = isSmall ? rows.sizes.small : rows.sizes.page
        VStack(spacing: 0) {
            thing.font(.system(size: size.symbolSize, weight: .named(rows.symbolWeight))).foregroundStyle(look.colour(rows.symbolInk, scheme: scheme))
                .padding(.bottom, size.thingGap).accessibilityHidden(true)
            EvenLines { Text(line).font(.system(size: size.lineSize, weight: .named(rows.lineWeight))).foregroundStyle(look.colour(rows.ink, scheme: scheme)) }
                .multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true).frame(maxWidth: size.wide)
            if let press { IconButton(name: press, title: press, variant: isSmall ? .secondary : .primary, size: isSmall ? .regular : .big, isBusy: isBusy, action: fill).padding(.top, size.buttonGap) }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, size.around)
    }
}

public extension EmptyPlace where Thing == Image {
    init(_ line: String, symbol: String, press: String? = nil, isBusy: Bool = false, isSmall: Bool = false, fill: @escaping () -> Void = {}) {
        self.init(line, press: press, isBusy: isBusy, isSmall: isSmall, fill: fill) { Image(systemName: symbol) }
    }
}
