#if os(iOS)
import SwiftUI

/// What everything that floats over a room is made of: the system's own glass where the phone has it, else frosted. Lit from
/// within: what is on.
public struct RoomGlass: ViewModifier {
    @Environment(\.xdiveLook) private var look
    var corner: CGFloat?
    var isLit = false
    var isPressable = false

    public init(corner: CGFloat? = nil, isLit: Bool = false, isPressable: Bool = false) {
        self.corner = corner
        self.isLit = isLit
        self.isPressable = isPressable
    }

    public func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: corner ?? look.radiusControl, style: .continuous)
        let tint = isLit ? look.inkColor.opacity(look.isDark ? 0.22 : 0.14) : look.surfaceColor.opacity(look.isDark ? 0.34 : 0.4)
        if #available(iOS 26, *) {
            content.glassEffect(.regular.tint(tint).interactive(isPressable), in: shape)
        } else {
            content.background {
                shape.fill(.ultraThinMaterial).overlay { shape.fill(tint) }
                    .overlay { shape.stroke(LinearGradient(colors: [look.inkColor.opacity(0.18), look.inkColor.opacity(0.02)], startPoint: .top, endPoint: .bottom), lineWidth: 1) }
                    .shadow(color: look.shadeColor.opacity(0.28), radius: 18, y: 8)
            }
        }
    }
}

/// The room's one spring, and nothing at all with Reduce Motion.
public extension Animation {
    static func room(_ isStill: Bool, _ response: Double = 0.38, _ damping: Double = 0.82) -> Animation {
        isStill ? .easeInOut(duration: 0.12) : .spring(response: response, dampingFraction: damping)
    }
}

/// Gives a little under the finger, and says at once that it felt it.
public struct RoomPress: ButtonStyle {
    @Environment(\.accessibilityReduceMotion) private var isStill
    public init() {}
    public func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .contentShape(Rectangle())
            .scaleEffect(configuration.isPressed && !isStill ? 0.94 : 1)
            .opacity(configuration.isPressed ? 0.86 : 1)
            .animation(.room(isStill, 0.24, 0.62), value: configuration.isPressed)
    }
}

/// The one thing to do on a screen, filled with the brand's own colour; or the quiet one beside it, in glass.
public struct RoomButton: View {
    @Environment(\.xdiveLook) private var look
    let title: String
    let isFirst: Bool
    let act: () -> Void

    public init(_ title: String, isFirst: Bool = true, act: @escaping () -> Void) {
        self.title = title
        self.isFirst = isFirst
        self.act = act
    }

    public var body: some View {
        Button(action: act) {
            let label = Text(title).font(look.font(.headline)).lineLimit(2).multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 20).padding(.vertical, 12).frame(maxWidth: .infinity, minHeight: 52)
            if isFirst {
                label.foregroundStyle(look.inkOnAccentColor)
                    .background(look.brandAccentColor, in: RoundedRectangle(cornerRadius: look.radiusControl, style: .continuous))
                    .shadow(color: look.brandAccentColor.opacity(0.35), radius: 18, y: 8)
            } else {
                label.foregroundStyle(look.inkColor).modifier(RoomGlass(isPressable: true))
            }
        }
        .buttonStyle(RoomPress())
    }
}

/// Where a shared picture lies now, and how large. It moves with every frame of a zoom, so only what stands on it follows it:
/// the screen around it holds it as plain state.
@MainActor
public final class PicturePlace: ObservableObject {
    @Published public internal(set) var frame = CGRect.zero
    /// Somebody looks closely, so the picture lies under everything else.
    @Published public internal(set) var isLarge = false
    public init() {}
}

/// A screen about one thing: what it looks like, and the words and keys that go with it. They stand in the middle, one under
/// the other, or side by side while the phone lies on its side, and scroll when there is no room for them.
public struct RoomMiddle<Thing: View, Words: View>: View {
    let thing: Thing
    let words: Words
    public init(@ViewBuilder thing: () -> Thing, @ViewBuilder words: () -> Words) {
        self.thing = thing()
        self.words = words()
    }

    public var body: some View {
        // Measured from outside: a scroll view asked for its own width from within never comes to rest while the phone turns.
        GeometryReader { place in
            let layout = place.isSideways ? AnyLayout(HStackLayout(spacing: 40)) : AnyLayout(VStackLayout(spacing: 32))
            ScrollView {
                layout { thing; words.frame(maxWidth: 360) }
                    .padding(.horizontal, 32)
                    .padding(.vertical, 24)
                    .frame(maxWidth: .infinity, minHeight: place.size.height)
            }
            .scrollBounceBehavior(.basedOnSize)
        }
    }
}

public extension GeometryProxy {
    /// The phone lies on its side. The edges that are kept clear count too, so a keyboard changes nothing.
    var isSideways: Bool {
        size.width + safeAreaInsets.leading + safeAreaInsets.trailing > size.height + safeAreaInsets.top + safeAreaInsets.bottom
    }
}

public extension View {
    /// Stands above the keyboard, also in an app whose own screens stay still behind it.
    func aboveKeyboard() -> some View { modifier(AboveKeyboard()) }
}

private struct AboveKeyboard: ViewModifier {
    /// Where the keyboard's top edge is in the display, and how much of this view it covers.
    @ViewState private var top = CGFloat.infinity
    @ViewState private var bottom = CGFloat.zero

    func body(content: Content) -> some View {
        content
            .safeAreaPadding(.bottom, max(0, bottom - top))
            .background { GeometryReader { place in Color.clear.onChange(of: place.frame(in: .global).maxY, initial: true) { _, now in bottom = now } } }
            .ignoresSafeArea(.keyboard)
            .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillChangeFrameNotification)) { note in
                guard let frame = note.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? CGRect else { return }
                withAnimation(.spring(duration: note.userInfo?[UIResponder.keyboardAnimationDurationUserInfoKey] as? Double ?? 0.25)) { top = frame.minY }
            }
    }
}

/// Lies between a large picture and what stands at the top of the display, so both can be seen.
public struct TopShade: View {
    @Environment(\.xdiveLook) private var look
    public init() {}

    public var body: some View {
        LinearGradient(colors: [look.backgroundColor.opacity(0.7), look.backgroundColor.opacity(0.36), look.backgroundColor.opacity(0)], startPoint: .top, endPoint: .bottom)
            .frame(height: 168).frame(maxHeight: .infinity, alignment: .top)
            .ignoresSafeArea().allowsHitTesting(false).accessibilityHidden(true)
            .transition(.opacity)
    }
}

/// One line that comes, is read, and goes.
public struct RoomLine: View {
    @Environment(\.xdiveLook) private var look
    let words: String
    public init(_ words: String) { self.words = words }

    public var body: some View {
        Text(words).font(look.font(.callout)).foregroundStyle(look.inkColor).multilineTextAlignment(.center)
            .padding(.horizontal, 16).padding(.vertical, 12).modifier(RoomGlass()).padding(.horizontal, 16)
            .transition(.blurReplace)
            .accessibilityAddTraits(.updatesFrequently)
    }
}

/// A picture wants the whole display now: the phone is on its side, and nobody touches it. An app with a bar of its own can
/// put the bar away meanwhile (`onPreferenceChange(WholeDisplay.self)`).
public struct WholeDisplay: PreferenceKey {
    public static let defaultValue = false
    public static func reduce(value: inout Bool, nextValue: () -> Bool) { value = value || nextValue() }
}

/// Knows when nobody has touched the picture for a while. On its side the picture then has the whole display.
@MainActor
public final class RestingHand: ObservableObject {
    @Published public private(set) var isResting = false
    private var rest: Task<Void, Never>?
    public init() {}

    public func touched() {
        rest?.cancel()
        if isResting { isResting = false }
        rest = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 3_500_000_000)
            if !Task.isCancelled { self?.isResting = true }
        }
    }
}

/// A screen somebody shares, a room's or the person's own computer: the picture under the hand, in its own light. When its line
/// is lost the last picture stays, and goes soft until it comes back.
public struct SharedScreen: View {
    let content: UIView
    let picture: CGSize?
    let light: [String]
    let isLost: Bool
    let isDrawing: Bool
    let colour: Color
    let name: String
    let place: PicturePlace
    let hands: RoomStage.Hands
    @Environment(\.accessibilityReduceMotion) private var isStill

    public init(content: UIView, picture: CGSize?, light: [String], isLost: Bool = false, isDrawing: Bool = false, colour: Color, name: String, place: PicturePlace, hands: RoomStage.Hands) {
        self.content = content
        self.picture = picture
        self.light = light
        self.isLost = isLost
        self.isDrawing = isDrawing
        self.colour = colour
        self.name = name
        self.place = place
        self.hands = hands
    }

    public var body: some View {
        var hands = hands
        hands.place = { [place] frame, zoom in
            DispatchQueue.main.async {
                if place.frame != frame { place.frame = frame }
                if place.isLarge != (zoom > 1.02) { place.isLarge = zoom > 1.02 }
            }
        }
        return ZStack {
            Following(light: light, place: place)
            RoomStage(content: content, picture: picture, isDrawing: isDrawing, colour: colour, name: name, hands: hands)
                .blur(radius: isLost ? (isStill ? 8 : 16) : 0)
                .opacity(isLost ? 0.55 : 1)
        }
        .animation(.easeInOut(duration: isStill ? 0.12 : 0.6), value: isLost)
        .ignoresSafeArea()
        // Somebody who watches touches nothing for a long time. The display stays on for them while there is a picture.
        .onChange(of: picture != nil && !isLost, initial: true) { _, isWatched in stayOn(isWatched) }
        .onDisappear { stayOn(false) }
    }

    /// The pictures that are watched now: a room and the person's own computer can both be open, and one may go first.
    private static var watched: Set<ObjectIdentifier> = []

    private func stayOn(_ isWatched: Bool) {
        if isWatched { Self.watched.insert(ObjectIdentifier(place)) } else { Self.watched.remove(ObjectIdentifier(place)) }
        UIApplication.shared.isIdleTimerDisabled = !Self.watched.isEmpty
    }

    private struct Following: View {
        let light: [String]
        @ObservedObject var place: PicturePlace
        var body: some View { SharedLight(colours: light, frame: place.frame) }
    }
}

/// The light a shared picture throws around itself: nine of its own colours, soft, and following it.
public struct SharedLight: View {
    let colours: [String]
    let frame: CGRect
    @Environment(\.xdiveLook) private var look
    @Environment(\.accessibilityReduceMotion) private var isStill

    /// Nine colours of a still picture, row by row, as the room page tells them of a moving one.
    public static func colours(of image: UIImage?) -> [String] {
        var pixels = [UInt8](repeating: 0, count: 36)
        guard let picture = image?.cgImage else { return [] }
        let isDrawn = pixels.withUnsafeMutableBytes { bytes in
            guard let small = CGContext(data: bytes.baseAddress, width: 3, height: 3, bitsPerComponent: 8, bytesPerRow: 12, space: CGColorSpaceCreateDeviceRGB(),
                                        bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return false }
            small.interpolationQuality = .medium
            small.draw(picture, in: CGRect(x: 0, y: 0, width: 3, height: 3))
            return true
        }
        guard isDrawn else { return [] }
        return stride(from: 0, to: 36, by: 4).map { String(format: "#%02x%02x%02x", pixels[$0], pixels[$0 + 1], pixels[$0 + 2]) }
    }

    public var body: some View {
        let seen = colours.compactMap { XdiveLookTokens.RGBA(css: $0)?.color }
        ZStack {
            if seen.count == 9 {
                MeshGradient(width: 3, height: 3, points: [[0, 0], [0.5, 0], [1, 0], [0, 0.5], [0.5, 0.5], [1, 0.5], [0, 1], [0.5, 1], [1, 1]], colors: seen)
                    .frame(width: frame.width * 1.16, height: frame.height + min(260, frame.height))
                    .blur(radius: 56)
                    .opacity(look.isDark ? 0.62 : 0.5)
                    .position(x: frame.midX, y: frame.midY)
                    .transition(.opacity)
            }
        }
        .animation(isStill ? nil : .smooth(duration: 0.9), value: colours)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

/// Something quiet to watch while something is on its way: three lights that find each other and part again. They are the
/// colours of whoever is waited for.
public struct RoomWaiting: View {
    @Environment(\.xdiveLook) private var look
    @Environment(\.accessibilityReduceMotion) private var isStill
    let colours: [Color]

    public init(colours: [Color] = []) { self.colours = colours }

    public var body: some View {
        let own = [look.portalGlow, look.info, look.warning].map(\.color)
        let three = (0..<3).map { colours.isEmpty ? own[$0] : colours[$0 % colours.count] }
        TimelineView(.animation(minimumInterval: 1.0 / 60, paused: isStill)) { time in
            let now = isStill ? 0.8 : time.date.timeIntervalSinceReferenceDate
            Canvas { context, size in
                let middle = CGPoint(x: size.width / 2, y: size.height / 2), reach = min(size.width, size.height) / 2
                context.addFilter(.blur(radius: reach * 0.16))
                context.blendMode = look.isDark ? .plusLighter : .normal
                for (index, colour) in three.enumerated() {
                    let turn = now * 0.9 + Double(index) * 2.094, out = reach * (0.34 + 0.16 * sin(now * 1.3 + Double(index)))
                    let spot = CGPoint(x: middle.x + cos(turn) * out, y: middle.y + sin(turn * 1.18) * out * 0.86)
                    let radius = reach * (0.3 + 0.05 * sin(now * 1.9 + Double(index) * 1.7))
                    context.fill(Path(ellipseIn: CGRect(x: spot.x - radius, y: spot.y - radius, width: radius * 2, height: radius * 2)), with: .color(colour.opacity(look.isDark ? 0.75 : 0.6)))
                }
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

/// A person's voice as a silk line, drawn only while there is something to hear or to come to rest.
struct VoiceLine: View {
    let level: @MainActor (TimeInterval) -> Double
    let colour: Color
    @Environment(\.accessibilityReduceMotion) private var isStill
    @ViewState private var held = Held()
    private final class Held { var level = 0.0 }

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 60, paused: false)) { time in
            let now = time.date.timeIntervalSinceReferenceDate
            Canvas { context, size in
                let heard = level(now)
                held.level += (heard - held.level) * (heard > held.level ? 0.35 : 0.12)
                for strand in 0..<3 {
                    var path = Path()
                    let phase = isStill ? 0 : now * (3.2 + Double(strand) * 0.9), height = size.height * (0.06 + 0.4 * held.level) * (1 - Double(strand) * 0.24)
                    for step in 0...28 {
                        let along = Double(step) / 28, edge = sin(along * .pi)
                        let y = size.height / 2 + sin(along * 8.4 + phase) * cos(along * 3.1 - phase * 0.6) * height * edge
                        let point = CGPoint(x: along * size.width, y: y)
                        if step == 0 { path.move(to: point) } else { path.addLine(to: point) }
                    }
                    context.stroke(path, with: .color(colour.opacity(1 - Double(strand) * 0.32)), style: StrokeStyle(lineWidth: 2.4 - CGFloat(strand) * 0.5, lineCap: .round, lineJoin: .round))
                }
            }
        }
        .accessibilityHidden(true)
    }
}
#endif
