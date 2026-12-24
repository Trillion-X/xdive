import SwiftUI

/// A group as one tile: whose faces, its name, how many. Family `group-tile`: `read-data/mac-look/group-tile.json`.
public struct GroupTileLook: LookRows {
    public static var key: String { "group-tile" }

    public struct Ground: Codable, Sendable, Equatable {
        public var opacity: Stated<Double>
        public var darkOpacity: Stated<Double>
        public var edgeOpacity: Double
        public var edgeWidth: Double
        /// Under a group nobody gave a colour.
        public var plain: Stated<LookColour>
        public var cornerRadius: Double
    }

    public struct Words: Codable, Sendable, Equatable {
        public var size: Double
        public var weight: String
        public var colour: LookColour
    }

    public struct Dot: Codable, Sendable, Equatable {
        public var size: Double
        public var ring: Double
        public var colour: LookColour
    }

    public var height: Double
    /// Between the tile's ends and what is in it, and between faces and words.
    public var inset: Double
    public var gap: Double
    public var faces: Int
    public var faceSize: Double
    /// How much of a face the next one covers.
    public var faceOverlap: Double
    public var faceRing: Double
    /// The colour of the ring that keeps two faces apart.
    public var ring: LookColour
    public var name: Words
    public var count: Words
    public var lineGap: Double
    public var icon: Double
    public var iconGap: Double
    public var minimumWords: Double
    public var maximumWords: Double
    public var dot: Dot
    public var ground: Ground
    /// The colours new groups get, one after the other.
    public var fresh: [String]

    /// How wide a tile is whose name and count are this wide. An open one has no faces: they stand beside it.
    public func width(name: Double, count: Double, faces shown: Int, hasIcon: Bool, isOpen: Bool) -> (tile: Double, words: Double) {
        let under = count + (hasIcon ? icon + iconGap : 0)
        let words = min(maximumWords, max(minimumWords, name, under))
        let many = isOpen ? 0 : min(faces, shown)
        let pile = many == 0 ? 0 : faceSize + Double(many - 1) * (faceSize - faceOverlap) + gap
        return (inset * 2 + pile + words, words)
    }
}

/// A group nobody has opened shows up to three faces on top of each other, its name and how many are in it. Open, it is the
/// head of its members, who stand beside it on the same ground.
public struct GroupTile<Face: View, Name: View>: View {
    private let count: Int
    private let says: String?
    private let icon: String?
    private let tint: Color?
    private let needs: Bool
    private let isOpen: Bool
    private let isLit: Bool
    private let hovered: Bool
    private let words: CGFloat
    private let face: (Int) -> Face
    private let name: Name

    @Environment(\.macLook) private var look
    @Environment(\.colorScheme) private var scheme

    /// - Parameters:
    ///   - says: Words in place of the number.
    ///   - icon: The name of a symbol, or any sign a person typed.
    ///   - needs: Somebody inside waits for the person. A closed group must not hide that.
    ///   - isLit: Something is held over it and would go in.
    ///   - words: How wide the name may be, from `GroupTileLook.width`.
    public init(
        count: Int, says: String? = nil, icon: String? = nil, tint: Color? = nil, needs: Bool = false, isOpen: Bool = false, isLit: Bool = false,
        hovered: Bool = false, words: CGFloat, @ViewBuilder face: @escaping (Int) -> Face, @ViewBuilder name: () -> Name
    ) {
        self.count = count
        self.says = says
        self.icon = icon
        self.tint = tint
        self.needs = needs
        self.isOpen = isOpen
        self.isLit = isLit
        self.hovered = hovered
        self.words = words
        self.face = face
        self.name = name()
    }

    public var body: some View {
        let rows = look.rows(GroupTileLook.self)
        HStack(spacing: CGFloat(rows.gap)) {
            if !isOpen, count > 0 { pile(rows) }
            VStack(alignment: .leading, spacing: CGFloat(rows.lineGap)) {
                name
                    .font(.system(size: CGFloat(rows.name.size), weight: .named(rows.name.weight)))
                    .foregroundStyle(look.colour(rows.name.colour, scheme: scheme))
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .leading)
                under(rows)
            }
            .frame(width: words)
        }
        .padding(.horizontal, CGFloat(rows.inset))
        .frame(height: CGFloat(rows.height))
        .background { if !isOpen || isLit { GroupGround(tint: tint, isLit: isLit, hovered: hovered) } }
        .contentShape(RoundedRectangle(cornerRadius: CGFloat(rows.ground.cornerRadius), style: .continuous))
    }

    private func under(_ rows: GroupTileLook) -> some View {
        HStack(spacing: CGFloat(rows.iconGap)) {
            if let icon { GroupSign(icon: icon, tint: tint, size: CGFloat(rows.icon)) }
            Text(says ?? "\(count)")
                .font(.system(size: CGFloat(rows.count.size), weight: .named(rows.count.weight)).monospacedDigit())
                .foregroundStyle(look.colour(rows.count.colour, scheme: scheme))
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func pile(_ rows: GroupTileLook) -> some View {
        let size = CGFloat(rows.faceSize), ring = CGFloat(rows.faceRing)
        return HStack(spacing: -CGFloat(rows.faceOverlap)) {
            ForEach(0..<min(count, rows.faces), id: \.self) { index in
                face(index)
                    .frame(width: size, height: size)
                    .background { Circle().fill(look.colour(rows.ring, scheme: scheme)).padding(-ring) }
                    .zIndex(Double(-index))
            }
        }
        .overlay(alignment: .topTrailing) { if needs { NeedsDot() } }
    }
}

/// The dot on something that waits for the person.
public struct NeedsDot: View {
    @Environment(\.macLook) private var look
    @Environment(\.colorScheme) private var scheme

    public init() {}

    public var body: some View {
        let rows = look.rows(GroupTileLook.self)
        Circle()
            .fill(look.colour(rows.dot.colour, scheme: scheme))
            .frame(width: CGFloat(rows.dot.size), height: CGFloat(rows.dot.size))
            .background { Circle().fill(look.colour(rows.ring, scheme: scheme)).padding(-CGFloat(rows.dot.ring)) }
    }
}

/// A group's own sign: a symbol by its name, or whatever a person typed for it.
public struct GroupSign: View {
    private let icon: String
    private let tint: Color?
    private let size: CGFloat

    @Environment(\.macLook) private var look
    @Environment(\.colorScheme) private var scheme

    public init(icon: String, tint: Color?, size: CGFloat) {
        self.icon = icon
        self.tint = tint
        self.size = size
    }

    public var body: some View {
        Group {
            if NSImage(systemSymbolName: icon, accessibilityDescription: nil) != nil {
                Image(systemName: icon)
                    .font(.system(size: size * 0.86, weight: .semibold))
                    .foregroundStyle(tint ?? look.colour(look.rows(GroupTileLook.self).name.colour, scheme: scheme))
            } else {
                Text(icon).font(.system(size: size * 0.92))
            }
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}

/// The ground a group stands on, in its colour. An open group's lies under all its members.
public struct GroupGround: View {
    private let tint: Color?
    private let isLit: Bool
    private let hovered: Bool
    private let cornerRadius: CGFloat?

    @Environment(\.macLook) private var look
    @Environment(\.colorScheme) private var scheme

    public init(tint: Color?, isLit: Bool = false, hovered: Bool = false, cornerRadius: CGFloat? = nil) {
        self.tint = tint
        self.isLit = isLit
        self.hovered = hovered
        self.cornerRadius = cornerRadius
    }

    public var body: some View {
        let rows = look.rows(GroupTileLook.self).ground
        let shape = RoundedRectangle(cornerRadius: cornerRadius ?? CGFloat(rows.cornerRadius), style: .continuous)
        let opacity = (scheme == .dark ? rows.darkOpacity : rows.opacity).value(hovered: hovered, pressed: isLit)
        shape
            .fill(tint?.opacity(opacity) ?? look.colour(rows.plain.value(hovered: hovered, pressed: isLit), scheme: scheme))
            .overlay {
                if let tint { shape.strokeBorder(tint.opacity(isLit ? 1 : rows.edgeOpacity), lineWidth: CGFloat(rows.edgeWidth) * (isLit ? 2 : 1)) }
            }
    }
}
