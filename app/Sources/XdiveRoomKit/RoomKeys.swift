#if os(iOS)
import SwiftUI

/// The three things a hand does in a room: talk, draw, and bring the cursor over. A hold on a key opens what is behind it.
/// They are one small view, so the app can stand them in its own bar: they need nothing but the room.
public struct RoomKeys: View {
    @ObservedObject var room: LiveRoom
    /// One over the other, by the thumb, while the phone is on its side.
    let isUpright: Bool
    @Environment(\.xdiveLook) private var look
    @Environment(\.accessibilityReduceMotion) private var isStill

    enum Key: Hashable { case voice, draw, cursor }
    /// The key that is held open.
    private var behind: Key? { get { room.held } nonmutating set { room.held = newValue } }

    public init(room: LiveRoom, isUpright: Bool = false) {
        self.room = room
        self.isUpright = isUpright
    }

    public var body: some View {
        let layout = isUpright ? AnyLayout(VStackLayout(spacing: 8)) : AnyLayout(HStackLayout(spacing: 8))
        layout {
            if room.mayAct {
                key(.draw, "Draw", isOn: room.isDrawing) { room.pressDraw() } face: { Image(systemName: "scribble.variable") }
                key(.voice, "Microphone", isOn: room.isVoiceOn, width: isUpright ? 56 : 120) { room.pressVoice() } face: {
                    if room.isVoiceOn {
                        OwnVoice(room: room, colour: look.brandAccentColor)
                            .padding(.horizontal, isUpright ? 8 : 16).transition(.opacity.combined(with: .scale(scale: 0.6)))
                    } else {
                        Image(systemName: "mic.slash").transition(.opacity.combined(with: .scale(scale: 0.6)))
                    }
                }
                key(.cursor, "Bring the cursor over", isOn: false) { room.bringCursor() } face: { Image(systemName: "cursorarrow.motionlines") }
            }
        }
        .roomWays(behind != nil, isUpright: isUpright) { if let behind { ways(behind) } }
        .animation(.room(isStill), value: room.mayAct)
        .animation(.room(isStill, 0.32, 0.78), value: behind)
        .animation(.room(isStill), value: room.isVoiceOn)
        .onChange(of: room.mayAct) { if !room.mayAct { behind = nil } }
    }

    private func key<Face: View>(_ key: Key, _ name: String, isOn: Bool, width: CGFloat = 56, act: @escaping () -> Void, @ViewBuilder face: @escaping () -> Face) -> some View {
        ThumbKey(name, isOn: isOn || behind == key, width: width, press: { behind = nil; act() }, hold: { behind = behind == key ? nil : key; room.feel(.pointed) }, face: face)
            .accessibilityIdentifier("room-key-\(key)")
    }

    @ViewBuilder
    private func ways(_ key: Key) -> some View {
        switch key {
        case .voice: way(room.isQuiet ? "Hear everyone" : "Quiet everyone", room.isQuiet ? "speaker.wave.2" : "speaker.slash") { room.quiet(!room.isQuiet) }
        case .draw:
            way(room.inkStays ? "Let drawings fade" : "Keep drawings", room.inkStays ? "wand.and.rays" : "pin") { room.inkStays.toggle() }
            if room.hasInk {
                way("Take back", "arrow.uturn.backward") { room.takeBack() }
                way("Take all back", "trash") { room.takeAllBack() }
            }
        case .cursor: way("Send the cursor back", "arrow.right.to.line") { room.sendCursorBack() }
        }
    }

    private func way(_ title: String, _ symbol: String, _ act: @escaping () -> Void) -> some View { RoomWay(title, symbol) { act(); behind = nil } }
}

/// This person's own voice as a line, for an app whose bar has a key of its own for the microphone.
public struct OwnVoice: View {
    let room: LiveRoom
    let colour: Color

    public init(room: LiveRoom, colour: Color) {
        self.room = room
        self.colour = colour
    }

    public var body: some View { VoiceLine(level: { room.page.voices.level(of: room.me, at: $0) }, colour: colour) }
}

/// One key by the thumb, lit from within while it is on. A quick press does its one thing, a hold opens what is behind it.
public struct ThumbKey<Face: View>: View {
    @Environment(\.xdiveLook) private var look
    let name: String
    let isOn: Bool
    let width: CGFloat
    let press: () -> Void
    let hold: (() -> Void)?
    let face: () -> Face

    public init(_ name: String, isOn: Bool = false, width: CGFloat = 56, press: @escaping () -> Void, hold: (() -> Void)? = nil, @ViewBuilder face: @escaping () -> Face) {
        self.name = name
        self.isOn = isOn
        self.width = width
        self.press = press
        self.hold = hold
        self.face = face
    }

    public var body: some View {
        let key = face()
            .font(look.font(.symbol(20)))
            .foregroundStyle(look.inkColor)
            .frame(width: width, height: 56)
            .modifier(RoomGlass(isLit: isOn, isPressable: true))
            .modifier(HoldOrPress(press: press, hold: hold))
            .transition(.scale(scale: 0.4).combined(with: .opacity))
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(name)
            .accessibilityAddTraits(isOn ? [.isButton, .isSelected] : .isButton)
            .accessibilityAction { press() }
        if let hold { key.accessibilityAction(named: "More") { hold() } } else { key }
    }
}

public extension View {
    /// What a held key opens, beside the keys: a few names, each one thing.
    func roomWays<Ways: View>(_ isOpen: Bool, isUpright: Bool = false, @ViewBuilder ways: () -> Ways) -> some View {
        modifier(RoomWays(isOpen: isOpen, isUpright: isUpright, ways: ways()))
    }
}

private struct RoomWays<Ways: View>: ViewModifier {
    @Environment(\.xdiveLook) private var look
    @Environment(\.accessibilityReduceMotion) private var isStill
    let isOpen: Bool
    let isUpright: Bool
    let ways: Ways

    func body(content: Content) -> some View {
        // A key is 56 deep, and 12 lie between it and what it opens.
        content.overlay(alignment: isUpright ? .trailing : .bottom) {
            if isOpen {
                VStack(spacing: 0) { ways }.padding(4).modifier(RoomGlass(corner: look.radiusControl + 4)).fixedSize()
                    .transition(.scale(scale: 0.5, anchor: isUpright ? .trailing : .bottom).combined(with: .opacity))
                    .padding(isUpright ? .trailing : .bottom, 68)
            }
        }
        .animation(.room(isStill, 0.32, 0.78), value: isOpen)
    }
}

/// One of the names a held key opens.
public struct RoomWay: View {
    @Environment(\.xdiveLook) private var look
    let title: String
    let symbol: String
    let act: () -> Void

    public init(_ title: String, _ symbol: String, act: @escaping () -> Void) {
        self.title = title
        self.symbol = symbol
        self.act = act
    }

    public var body: some View {
        Button(action: act) {
            HStack(spacing: 12) {
                Image(systemName: symbol).font(look.font(.symbol(17))).frame(width: 24)
                Text(title).font(look.font(.headline))
                Spacer(minLength: 0)
            }
            .foregroundStyle(look.inkColor)
            .padding(.horizontal, 16)
            .frame(minHeight: 48)
        }
        .buttonStyle(RoomPress())
    }
}

/// A quick press does one thing, a finger that rests does another. It gives under the finger at once.
struct HoldOrPress: ViewModifier {
    let press: () -> Void
    let hold: (() -> Void)?
    @Environment(\.accessibilityReduceMotion) private var isStill
    @GestureState private var isDown = false
    @ViewState private var held = false
    @ViewState private var resting: Task<Void, Never>?

    func body(content: Content) -> some View {
        content
            .contentShape(Rectangle())
            .scaleEffect(isDown && !isStill ? 0.92 : 1)
            .animation(.room(isStill, 0.24, 0.6), value: isDown)
            .gesture(
                DragGesture(minimumDistance: 0)
                    .updating($isDown) { _, down, _ in down = true }
                    .onChanged { value in
                        if hypot(value.translation.width, value.translation.height) > 24 { resting?.cancel() }
                        guard resting == nil, let hold else { return }
                        held = false
                        resting = Task {
                            try? await Task.sleep(nanoseconds: 380_000_000)
                            if !Task.isCancelled { held = true; hold() }
                        }
                    }
                    .onEnded { value in
                        resting?.cancel()
                        resting = nil
                        if !held, hypot(value.translation.width, value.translation.height) < 24 { press() }
                    }
            )
            .onChange(of: isDown) { _, down in if !down { resting?.cancel(); resting = nil } }
    }
}
#endif
