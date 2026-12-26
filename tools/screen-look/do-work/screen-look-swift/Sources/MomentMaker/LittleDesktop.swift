import ScreenLookMacChrome
import SwiftUI

/// A small picture of a desktop with something on it, in whatever room it is given. It has no names and no icons, so it is anybody's.
struct LittleDesktop<Over: View>: View {
    private let over: Over

    @Environment(\.macLook) private var look
    @Environment(\.colorScheme) private var scheme

    init(@ViewBuilder over: () -> Over) { self.over = over() }

    var body: some View {
        let rows = look.rows(MomentMakerLook.self).desktop
        let shape = RoundedRectangle(cornerRadius: CGFloat(rows.cornerRadius), style: .continuous)
        Color.clear
            .overlay {
                GeometryReader { space in
                    let size = space.size
                    ZStack(alignment: .topLeading) {
                        LinearGradient(colors: [colour(rows.top), colour(rows.bottom)], startPoint: .top, endPoint: .bottom)
                        colour(rows.bar).frame(height: size.height * CGFloat(rows.barTall))
                        ForEach(rows.windows.indices, id: \.self) { index in
                            let window = RoundedRectangle(cornerRadius: CGFloat(rows.windowRadius), style: .continuous)
                            window.fill(colour(rows.window))
                                .overlay { window.strokeBorder(colour(rows.windowEdge), lineWidth: 0.5) }
                                .inBox(rows.windows[index], of: size)
                        }
                        RoundedRectangle(cornerRadius: CGFloat(rows.windowRadius), style: .continuous)
                            .fill(colour(rows.dock))
                            .inBox(rows.dockBox, of: size)
                        over.frame(width: size.width, height: size.height)
                    }
                }
            }
            .clipShape(shape)
            .overlay { shape.strokeBorder(colour(rows.edge), lineWidth: CGFloat(rows.edgeWidth)) }
    }

    private func colour(_ pair: LookColour) -> Color { look.colour(pair, scheme: scheme) }
}

extension View {
    /// Puts the view in a box given as shares of a size: left, top, wide, tall.
    func inBox(_ box: [Double], of size: CGSize) -> some View {
        let box = box.count == 4 ? box : [0, 0, 1, 1]
        return frame(width: size.width * box[2], height: size.height * box[3])
            .offset(x: size.width * box[0], y: size.height * box[1])
    }
}

/// A still of a moment, drawn from its row alone: its colour, its pictures as many as it says, or its words. For a moment
/// that has no picture file yet. With a picture file, that one on the moment's own colour. The same row gives the same still.
public struct MomentStill: View {
    /// `small` shows the one thing that stands for it, `ground` its colour alone, while it plays in front.
    public enum Shows: Sendable { case everything, small, ground }

    private let row: MomentValue
    private let still: Image?
    private let shows: Shows
    private let picture: (String) -> Image?

    /// `still` is the moment's picture file, see-through where nothing is. `picture` gives the image for a name such as `gold-coin`. Nil: the name is drawn as an emoji.
    public init(row: MomentValue, still: Image? = nil, shows: Shows = .everything, picture: @escaping (String) -> Image?) {
        self.row = row
        self.still = still
        self.shows = shows
        self.picture = picture
    }

    public var body: some View {
        GeometryReader { space in
            let things = still == nil && shows == .everything ? Self.things(in: row) : []
            let ground = row["colour"].words.flatMap(Color.init(hex:))
            ZStack {
                if let ground {
                    LinearGradient(colors: [ground.opacity(0.62), ground], startPoint: .top, endPoint: .bottom)
                }
                if shows == .small {
                    if let one = Self.one(of: row) { draw(one, side: min(space.size.width, space.size.height) * 0.62) } else { emblem(space.size) }
                } else if shows == .everything, let still {
                    still.resizable().interpolation(.high).scaledToFit()
                } else if shows == .everything, things.isEmpty {
                    emblem(space.size)
                }
                ForEach(things.indices, id: \.self) { index in
                    let thing = things[index]
                    let side = thing.size * space.size.width
                    draw(thing.name, side: side)
                        .rotationEffect(.degrees(thing.turn))
                        .position(x: thing.x * space.size.width, y: thing.y * space.size.height)
                }
            }
            .frame(width: space.size.width, height: space.size.height)
        }
        .accessibilityHidden(true)
    }

    @ViewBuilder
    private func draw(_ name: String, side: Double) -> some View {
        if let image = picture(name) {
            image.resizable().scaledToFit().frame(width: side, height: side)
        } else {
            Text(name).font(.system(size: side * 0.8)).fixedSize()
        }
    }

    /// No picture falls or stands in it: its symbol, or the first words it shows.
    @ViewBuilder
    private func emblem(_ size: CGSize) -> some View {
        if let icon = row["icon"].words, icon.hasPrefix("symbol:") {
            Image(systemName: String(icon.dropFirst(7))).font(.system(size: size.height * 0.42, weight: .medium)).foregroundStyle(.white)
        } else if let icon = row["icon"].words, icon.hasPrefix("picture:") {
            draw(String(icon.dropFirst(8)), side: size.height * 0.62)
        } else {
            let words = row["do"].list.compactMap { $0["text"].words }.first { !$0.contains("{") } ?? row["name"].words ?? ""
            Text(words)
                .font(.system(size: size.height * 0.2, weight: .heavy))
                .foregroundStyle(.white)
                .minimumScaleFactor(0.5)
                .multilineTextAlignment(.center)
                .padding(size.height * 0.1)
        }
    }

    /// The picture that stands for it alone: its icon, its still, or the biggest one in it. Nil: its icon is a symbol, or it has none.
    static func one(of row: MomentValue) -> String? {
        if row["icon"].words?.hasPrefix("symbol:") == true { return nil }
        let said = [row["icon"], row["still"]].compactMap { $0.words }.first { $0.hasPrefix("picture:") }
        return said.map { String($0.dropFirst(8)) } ?? things(in: row).max { $0.size < $1.size }?.name
    }

    struct Thing: Equatable {
        var name: String
        var x, y, size, turn: Double
    }

    /// The pictures of the row's steps and where each one stands, in shares of the still.
    static func things(in row: MomentValue) -> [Thing] {
        var dice = Dice(seed: (row["id"].words ?? row["name"].words ?? "").utf8.reduce(5381) { ($0 &* 33) ^ UInt64($1) })
        var things: [Thing] = []
        let named = Set(row["do"].list.compactMap { $0["as"].words })
        for step in row["do"].list {
            guard let name = pictureName(step["play"].words, in: row), things.count < 24 else { continue }
            // What goes along with another thing, as the sparks behind a plane do, would cover it here.
            if let other = step["with"]["place"].words, named.contains(other) { continue }
            let many = Int(min(18, max(1, step["with"]["many"].number ?? 1)))
            // On a tile a coin of three hundredths of the screen would be a dot, so small things are drawn bigger.
            let size = min(0.62, 0.11 + (step["with"]["size"].number ?? 0.1) * 0.9)
            if many == 1 {
                let place = step["with"]["place"].list.compactMap(\.number)
                things.append(Thing(name: name, x: place.count == 2 ? place[0] : 0.5, y: place.count == 2 ? place[1] : 0.5, size: max(size, 0.3), turn: 0))
                continue
            }
            // One in each column, so they never all fall on one spot.
            for one in 0..<many {
                let column = (Double(one) + 0.2 + 0.6 * dice.roll()) / Double(many)
                let near = 0.75 + 0.5 * dice.roll()
                things.append(Thing(name: name, x: column, y: 0.08 + 0.84 * dice.roll(), size: size * near, turn: -35 + 70 * dice.roll()))
            }
        }
        return things
    }

    /// `picture:gold-coin`, or a blank in curly brackets that starts as one.
    private static func pictureName(_ play: String?, in row: MomentValue) -> String? {
        guard var play else { return nil }
        if play.hasPrefix("{"), play.hasSuffix("}") { play = row["blanks"][String(play.dropFirst().dropLast())]["start"].words ?? "" }
        return play.hasPrefix("picture:") ? String(play.dropFirst(8)) : nil
    }

    /// Always the same numbers for the same seed.
    private struct Dice {
        var seed: UInt64
        mutating func roll() -> Double {
            seed &+= 0x9E37_79B9_7F4A_7C15
            var mixed = seed
            mixed = (mixed ^ (mixed >> 30)) &* 0xBF58_476D_1CE4_E5B9
            mixed = (mixed ^ (mixed >> 27)) &* 0x94D0_49BB_1331_11EB
            return Double((mixed ^ (mixed >> 31)) >> 11) / Double(1 << 53)
        }
    }
}

extension Color {
    /// #RRGGBB, as rows write a colour.
    init?(hex: String) {
        guard hex.hasPrefix("#"), hex.count == 7, let value = UInt32(hex.dropFirst(), radix: 16) else { return nil }
        self.init(.sRGB, red: Double(value >> 16 & 0xFF) / 255, green: Double(value >> 8 & 0xFF) / 255, blue: Double(value & 0xFF) / 255)
    }
}
