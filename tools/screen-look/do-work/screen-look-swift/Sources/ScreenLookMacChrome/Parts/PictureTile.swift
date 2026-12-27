import SwiftUI

/// One size of the picture tile and of the grid it stands in. Row path: `picture-tile.sizes.regular` or `.small`.
public struct PictureTileSizeRows: Codable, Sendable, Equatable {
    public var across: Int
    public var gap: Double
    public var lineGap: Double
    public var wideByTall: Double
    public var cornerRadius: Double
    public var title: PartTextLook
    public var titleGap: Double
    public var titleLines: Int
    public var actionGap: Double
    /// Between the buttons and the picture's lower edge.
    public var actionInset: Double
    /// How big the switch in the corner is, next to the one in a settings row, and how far it stands from the edges.
    public var switchScale: Double
    public var switchInset: Double
}

/// A line around a picture: its colour and width.
public struct PictureTileRing: Codable, Sendable, Equatable {
    public var colour: LookColour
    public var width: Double
}

/// The picture tile's numbers and colours. Family `picture-tile`: `read-data/mac-look/picture-tile.json`.
public struct PictureTileLook: LookRows {
    public static var key: String { "picture-tile" }

    public struct Sizes: Codable, Sendable, Equatable {
        public var regular: PictureTileSizeRows
        public var small: PictureTileSizeRows
    }

    public var sizes: Sizes
    public var titleHover: LookColour
    /// Behind the picture, for one that is partly see-through.
    public var ground: LookColour
    public var edge: LookColour
    public var edgeWidth: Double
    /// Between the picture and a ring around it.
    public var ringGap: Double
    /// The keyboard is on it.
    public var here: PictureTileRing
    /// It is the one in use.
    public var chosen: PictureTileRing
    public var hoverScale: Double
    public var motion: AnimationLook
    /// How long the pointer rests before the picture comes alive. A pointer on its way somewhere else wakes nothing.
    public var restSeconds: Double

    public func size(_ kind: PictureTileSize) -> PictureTileSizeRows {
        kind == .small ? sizes.small : sizes.regular
    }
}

public enum PictureTileSize: Sendable {
    case regular
    case small
}

/// One small button on a tile: what a screen reader calls it, its symbol, and what it does.
public struct PictureTileAction: Identifiable {
    public var name: String
    public var symbol: String
    public var isActive: Bool
    public var shortcut: KeyboardShortcut?
    public var action: () -> Void
    public var id: String { name }

    public init(name: String, symbol: String, isActive: Bool = false, shortcut: KeyboardShortcut? = nil, action: @escaping () -> Void) {
        self.name = name
        self.symbol = symbol
        self.isActive = isActive
        self.shortcut = shortcut
        self.action = action
    }
}

/// The switch in the corner of a tile, for something that can happen by itself. `name` says when: "When somebody buys something".
public struct PictureTileSwitch {
    public var name: String
    public var isOn: Bool
    public var shortcut: KeyboardShortcut?
    public var turn: (Bool) -> Void

    public init(name: String, isOn: Bool, shortcut: KeyboardShortcut? = nil, turn: @escaping (Bool) -> Void) {
        self.name = name
        self.isOn = isOn
        self.shortcut = shortcut
        self.turn = turn
    }
}

/// A picture that comes alive while the pointer rests on it, with its name below. One click takes it. Small buttons and a
/// switch come with the pointer or the keyboard, and a right click lists the same ones by name. A switch that is on is always
/// there. `picture` is told whether it is alive, so at rest it can be a plain still that costs nothing.
public struct PictureTile<Picture: View>: View {
    private let title: String
    private let spoken: String?
    private let size: PictureTileSize
    private let showsTitle: Bool
    private let isHere: Bool
    private let isChosen: Bool
    private let keepsActions: Bool
    private let actions: [PictureTileAction]
    private let toggle: PictureTileSwitch?
    private let onRest: ((Bool) -> Void)?
    private let action: () -> Void
    private let picture: (Bool) -> Picture

    @State private var hovered = false
    @State private var rested = false
    @Environment(\.macLook) private var look

    /// - Parameters:
    ///   - spoken: What a screen reader adds to the title.
    ///   - isHere: The keyboard is on it: it is alive and shows its buttons, as under the pointer.
    ///   - keepsActions: Its buttons are there without the pointer.
    ///   - onRest: The pointer came to rest on it (true) or left it (false).
    public init(
        title: String,
        spoken: String? = nil,
        size: PictureTileSize = .regular,
        showsTitle: Bool = true,
        isHere: Bool = false,
        isChosen: Bool = false,
        keepsActions: Bool = false,
        actions: [PictureTileAction] = [],
        toggle: PictureTileSwitch? = nil,
        onRest: ((Bool) -> Void)? = nil,
        action: @escaping () -> Void,
        @ViewBuilder picture: @escaping (Bool) -> Picture
    ) {
        self.title = title
        self.spoken = spoken
        self.size = size
        self.showsTitle = showsTitle
        self.isHere = isHere
        self.isChosen = isChosen
        self.keepsActions = keepsActions
        self.actions = actions
        self.toggle = toggle
        self.onRest = onRest
        self.action = action
        self.picture = picture
    }

    public var body: some View {
        let rows = look.rows(PictureTileLook.self)
        let sizes = rows.size(size)
        Button(action: action) {
            PictureTileDrawing(title: showsTitle ? title : nil, size: size, hovered: hovered || isHere, isHere: isHere, isChosen: isChosen) {
                picture(rested || isHere)
            }
        }
        .buttonStyle(TactilePressStyle())
        .overlay(alignment: .top) {
            let isAtHand = hovered || isHere || keepsActions
            if isAtHand || toggle?.isOn == true {
                // The same shape as the picture, so what stands on it keeps its place whatever the name below takes.
                Color.clear
                    .aspectRatio(CGFloat(sizes.wideByTall), contentMode: .fit)
                    .allowsHitTesting(false)
                    .overlay(alignment: .bottom) {
                        if isAtHand, !actions.isEmpty {
                            HStack(spacing: CGFloat(sizes.actionGap)) {
                                ForEach(actions) { one in
                                    IconButton(name: one.name, symbol: one.symbol, size: .large, isActive: one.isActive, tooltip: one.name, action: one.action)
                                        .keyboardShortcut(one.shortcut)
                                }
                            }
                            .padding(.bottom, CGFloat(sizes.actionInset))
                        }
                    }
                    .overlay(alignment: .topTrailing) {
                        if let toggle {
                            SwitchButton(toggle.name, isOn: toggle.isOn, scale: sizes.switchScale, around: sizes.switchInset, turn: toggle.turn)
                                .keyboardShortcut(toggle.shortcut)
                                .tooltip(toggle.name, name: toggle.name)
                        }
                    }
                    .transition(.opacity)
            }
        }
        .contextMenu {
            if let toggle { Toggle(toggle.name, isOn: Binding(get: { toggle.isOn }, set: toggle.turn)) }
            ForEach(actions) { one in
                Button(action: one.action) { Label(one.name, systemImage: one.symbol) }
            }
        }
        .onHover { hovered = $0 }
        .onRest(after: rows.restSeconds) { over in
            rested = over
            onRest?(over)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel([title, spoken].compactMap { $0 }.joined(separator: ". "))
        .accessibilityValue(toggle.map { $0.isOn ? look.rows(RowLook.self).onWord : look.rows(RowLook.self).offWord } ?? "")
        .accessibilityAddTraits(isChosen ? [.isButton, .isSelected] : .isButton)
        .accessibilityAction { action() }
        .accessibilityActions {
            if let toggle { Button(toggle.name) { toggle.turn(!toggle.isOn) } }
            ForEach(actions) { one in Button(one.name, action: one.action) }
        }
    }
}

/// The tile drawn from its state alone, so a picture can set the pointer and the rings.
public struct PictureTileDrawing<Picture: View>: View {
    private let title: String?
    private let size: PictureTileSize
    private let hovered: Bool
    private let isHere: Bool
    private let isChosen: Bool
    private let picture: Picture

    @Environment(\.macLook) private var look
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    public init(
        title: String?, size: PictureTileSize = .regular, hovered: Bool = false, isHere: Bool = false, isChosen: Bool = false,
        @ViewBuilder picture: () -> Picture
    ) {
        self.title = title
        self.size = size
        self.hovered = hovered
        self.isHere = isHere
        self.isChosen = isChosen
        self.picture = picture()
    }

    public var body: some View {
        let rows = look.rows(PictureTileLook.self)
        let sizes = rows.size(size)
        let shape = RoundedRectangle(cornerRadius: CGFloat(sizes.cornerRadius), style: .continuous)
        VStack(spacing: CGFloat(sizes.titleGap)) {
            Color.clear
                .aspectRatio(CGFloat(sizes.wideByTall), contentMode: .fit)
                .overlay { picture }
                .background(look.colour(rows.ground, scheme: scheme))
                .clipShape(shape)
                .overlay { shape.strokeBorder(look.colour(rows.edge, scheme: scheme), lineWidth: CGFloat(rows.edgeWidth)) }
                .overlay { ring(rows, radius: sizes.cornerRadius) }
                .scaleEffect(hovered && !reduceMotion ? CGFloat(rows.hoverScale) : 1)
            if let title {
                Text(title)
                    .font(.system(size: CGFloat(sizes.title.size), weight: sizes.title.weight.value))
                    .foregroundStyle(look.colour(hovered || isChosen ? rows.titleHover : sizes.title.colour, scheme: scheme))
                    .lineLimit(sizes.titleLines)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: .infinity)
            }
        }
        .contentShape(Rectangle())
        .animation(look.partAnimation(rows.motion, reduceMotion: reduceMotion), value: hovered)
    }

    @ViewBuilder
    private func ring(_ rows: PictureTileLook, radius: Double) -> some View {
        if let ring = isHere ? rows.here : isChosen ? rows.chosen : nil {
            let out = rows.ringGap + ring.width
            RoundedRectangle(cornerRadius: CGFloat(radius + out), style: .continuous)
                .strokeBorder(look.colour(ring.colour, scheme: scheme), lineWidth: CGFloat(ring.width))
                .padding(CGFloat(-out))
        }
    }
}

/// Picture tiles side by side, as many as the row says. Only the ones that can be seen are made.
public struct PictureTileGrid<Content: View>: View {
    private let size: PictureTileSize
    private let across: Int?
    private let content: Content

    @Environment(\.macLook) private var look

    public init(size: PictureTileSize = .regular, across: Int? = nil, @ViewBuilder content: () -> Content) {
        self.size = size
        self.across = across
        self.content = content()
    }

    public var body: some View {
        let sizes = look.rows(PictureTileLook.self).size(size)
        LazyVGrid(
            columns: Array(repeating: GridItem(.flexible(), spacing: CGFloat(sizes.gap), alignment: .top), count: max(1, across ?? sizes.across)),
            alignment: .leading,
            spacing: CGFloat(sizes.lineGap)
        ) { content }
    }
}

public extension View {
    /// Says true once the pointer has rested here for `seconds`, and false when it leaves after that. A pointer that only
    /// passes by says nothing.
    func onRest(after seconds: Double, perform: @escaping (Bool) -> Void) -> some View {
        modifier(PointerRest(seconds: seconds, perform: perform))
    }
}

private struct PointerRest: ViewModifier {
    let seconds: Double
    let perform: (Bool) -> Void
    @State private var waiting: Task<Void, Never>?
    @State private var rested = false

    func body(content: Content) -> some View {
        content
            .onHover { over in
                waiting?.cancel()
                guard over else { return leave() }
                waiting = Task { @MainActor in
                    try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
                    guard !Task.isCancelled else { return }
                    rested = true
                    perform(true)
                }
            }
            // What scrolls away under the pointer never hears that the pointer left.
            .onDisappear {
                waiting?.cancel()
                leave()
            }
    }

    private func leave() {
        guard rested else { return }
        rested = false
        perform(false)
    }
}
