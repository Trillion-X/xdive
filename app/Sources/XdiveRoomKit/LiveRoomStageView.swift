#if os(iOS)
import SwiftUI

/// A live room on the phone: the shared screen edge to edge, and the people in it. Before a room there is its door, and after
/// it one line that says it is over.
public struct LiveRoomStageView: View {
    @StateObject private var room: LiveRoom
    private let more: RoomDoorMore?
    private let showsKeys: Bool
    private let bringsLight: Bool
    private let leave: (() -> Void)?

    /// `more` puts a small way to another screen on the door, for an app that has no list of its own places.
    public init(transport: RoomTransportClient, more: RoomDoorMore? = nil) {
        self.init(room: LiveRoom(transport: transport), more: more)
    }

    /// `showsKeys` off: the app stands `RoomKeys` in its own bar. `bringsLight` off: the app has its own light behind it.
    /// `leave`: a way out, for a place that has none.
    public init(room: @autoclosure @escaping () -> LiveRoom, more: RoomDoorMore? = nil, showsKeys: Bool = true, bringsLight: Bool = true, leave: (() -> Void)? = nil) {
        _room = StateObject(wrappedValue: room())
        self.more = more
        self.showsKeys = showsKeys
        self.bringsLight = bringsLight
        self.leave = leave
    }

    public var body: some View {
        RoomScene(room: room, transport: room.transport, page: room.page, more: more, showsKeys: showsKeys, bringsLight: bringsLight, leave: leave)
    }
}

/// Another screen of the app's, behind words on the room's door. It is given a way to close itself.
public struct RoomDoorMore {
    let title: String
    let screen: (_ close: @escaping () -> Void) -> AnyView

    public init(_ title: String, @ViewBuilder screen: @escaping (_ close: @escaping () -> Void) -> some View) {
        self.title = title
        self.screen = { AnyView(screen($0)) }
    }
}

private struct RoomScene: View {
    @ObservedObject var room: LiveRoom
    let transport: RoomTransportClient
    @ObservedObject var page: RoomPage
    let more: RoomDoorMore?
    let showsKeys: Bool
    let bringsLight: Bool
    let leave: (() -> Void)?
    @ViewState private var place = PicturePlace()
    @ViewState private var isLarge = false
    @StateObject private var hand = RestingHand()
    @ViewState private var isLost = false
    @ViewState private var showsMore = false
    @Environment(\.colorScheme) private var scheme
    @Environment(\.xdiveHostConfig) private var config
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var isStill
    @Environment(\.accessibilityVoiceOverEnabled) private var isSpoken

    private var look: XdiveLookTokens { config.tokens(for: scheme) }
    private enum Scene: Equatable { case door, room, over(RoomEnd) }
    private var scene: Scene {
        if let end = transport.end { return .over(end) }
        if transport.phase == .idle { return .door }
        if case .over = page.line, transport.phase != .connected { return .over(.gone) }
        return .room
    }

    var body: some View {
        GeometryReader { proxy in
            let isSideways = proxy.isSideways
            ZStack {
                if bringsLight { RoomLight().ignoresSafeArea() }
                switch scene {
                case .door:
                    RoomDoor(room: room, isSideways: isSideways, more: more.map { more in (more.title, { showsMore = true }) }, leave: leave)
                        .transition(isStill ? .opacity : .scale(scale: 1.3).combined(with: .opacity))
                case .room:
                    stage(isSideways, proxy.safeAreaInsets).transition(isStill ? .opacity : .scale(scale: 0.88).combined(with: .opacity))
                case let .over(end):
                    RoomOver(room: room, end: end).transition(isStill ? .opacity : .scale(scale: 0.94).combined(with: .opacity))
                }
            }
            .frame(width: proxy.size.width, height: proxy.size.height)
        }
        .animation(.room(isStill, 0.5, 0.86), value: scene)
        .xdiveLook(look)
        .tint(look.brandAccentColor)
        .onChange(of: scenePhase) { _, now in if now == .active { Task { await transport.reconnectAndFlush() } } }
        .task(id: transport.phase == .connected && page.line != .lost) {
            // A short hiccup is nobody's business.
            let isWell = transport.phase == .connected && page.line != .lost
            if !isWell { try? await Task.sleep(nanoseconds: 700_000_000) }
            if !Task.isCancelled { isLost = !isWell && transport.phase != .connecting }
        }
        .onChange(of: isLost) { if isLost { room.feel(.lost) } }
        .fullScreenCover(isPresented: $showsMore) {
            if let more { more.screen { showsMore = false }.xdiveLook(look).background { RoomLight().ignoresSafeArea() } }
        }
    }

    // MARK: The room

    private func stage(_ isSideways: Bool, _ safe: EdgeInsets) -> some View {
        let ask = transport.snapshot?.pendingConfirm
        // On its side the picture has the whole display: what stands on it goes when nobody touches it.
        let isAway = isSideways && hand.isResting && ask == nil && room.opened == nil && room.held == nil && !isLost && !isSpoken && page.picture != nil
        return ZStack {
            picture
            if isLarge, !isAway { TopShade() }
            if isLost || page.picture == nil && !page.keepsOwnKeys && !RoomTransportClient.isDemo { waiting.transition(.opacity) }
            CrossingCursor(room: room, place: place).ignoresSafeArea()
            if room.opened != nil {
                Color.clear.contentShape(Rectangle()).ignoresSafeArea().onTapGesture { room.opened = nil }.accessibilityHidden(true)
            }
            VStack(spacing: 8) {
                if !page.keepsOwnKeys {
                    RoomPeople(room: room, people: room.people, isAsleep: isLost, isSmall: isSideways || isLarge, asks: ask?.actorID)
                    if page.screens.count > 1 { screens }
                }
                if let peer = room.people.first(where: { $0.id == room.opened }) {
                    PersonCard(room: room, peer: peer, leave: leave.map { leave in { room.opened = nil; leave() } })
                        .padding(.horizontal, 16)
                        .transition(isStill ? .opacity : .scale(scale: 0.6, anchor: .top).combined(with: .opacity))
                }
                Spacer(minLength: 0)
                if let word = room.word { RoomLine(word) }
                if let ask { RoomAsk(room: room, ask: ask).padding(.horizontal, 16).transition(isStill ? .opacity : .move(edge: .bottom).combined(with: .scale(scale: 0.8)).combined(with: .opacity)) }
                else if showsKeys, !isSideways, !page.keepsOwnKeys { RoomKeys(room: room) }
            }
            .padding(.top, 8)
            .padding(.bottom, 12)
            .opacity(isAway ? 0 : 1)
            .allowsHitTesting(!isAway)
            if showsKeys, isSideways, ask == nil, !page.keepsOwnKeys {
                RoomKeys(room: room, isUpright: true).frame(maxWidth: .infinity, alignment: .trailing).padding(.trailing, 12)
                    .opacity(isAway ? 0 : 1).allowsHitTesting(!isAway)
            }
        }
        .animation(.room(isStill), value: ask)
        .animation(.room(isStill), value: room.opened)
        .animation(.room(isStill), value: room.word)
        .animation(.room(isStill), value: room.fresh)
        .animation(.easeInOut(duration: isStill ? 0.12 : 0.35), value: isAway)
        .animation(.room(isStill), value: isLarge)
        .onReceive(place.$isLarge) { isLarge = $0 }
        .preference(key: WholeDisplay.self, value: isAway)
        // Turned over, everything shows where it stands now before it leaves.
        .onChange(of: isSideways, initial: true) { hand.touched() }
    }

    @ViewBuilder
    private var picture: some View {
        let isMadeUp = RoomTransportClient.isDemo && transport.activeRoomURL == nil
        SharedScreen(content: isMadeUp ? MadeUpScreen.view : page.view, picture: isMadeUp ? MadeUpScreen.size : page.picture, light: isMadeUp ? MadeUpScreen.light : page.light,
                     isLost: isLost, isDrawing: room.isDrawing, colour: look.own(room.me).color, name: "Shared screen", place: place, hands: hands)
            .opacity(isMadeUp || page.picture != nil || page.keepsOwnKeys ? 1 : 0)
            .id(isMadeUp)
    }

    private var hands: RoomStage.Hands {
        var hands = RoomStage.Hands()
        let colour = look.own(room.me).cssHex
        hands.tap = { room.ping(at: $0) }
        hands.point = room.mayAct ? { room.point(at: $0) } : nil
        hands.stroke = { await room.draw($0, width: $1, colour: colour) }
        hands.touched = { finger in
            room.gaze.finger = finger
            hand.touched()
            if finger != nil, room.held != nil { room.held = nil }
        }
        return hands
    }

    private var screens: some View {
        HStack(spacing: 4) {
            ForEach(page.screens) { screen in
                Button { page.show(screen) } label: {
                    Text(screen.name).font(look.font(.callout, weight: screen.isShown ? .semibold : .regular)).lineLimit(1)
                        .foregroundStyle(screen.isShown ? look.inkColor : look.inkSecondaryColor)
                        .padding(.horizontal, 12).frame(minHeight: 44)
                }
                .buttonStyle(RoomPress()).accessibilityAddTraits(screen.isShown ? .isSelected : [])
            }
        }
        .padding(.horizontal, 16)
    }

    private var waiting: some View {
        VStack(spacing: 8) {
            RoomWaiting(colours: room.people.map { look.own($0).color }).frame(width: 200, height: 200)
            LateWords(words: waitsFor, isOverPicture: page.picture != nil).padding(.horizontal, 32)
        }
    }

    private var waitsFor: String {
        if isLost { return transport.phase == .offline ? "No internet. The room comes back with it." : "Finding the room again" }
        guard transport.phase == .connected else { return "Joining" }
        let others = room.people.filter { $0.id != room.me }
        guard let host = others.first(where: { $0.permission == .host }) ?? others.first else { return "Nobody else is here yet" }
        return "\(host.displayName) isn’t showing a screen yet"
    }
}

/// Says what is waited for, once the wait is long enough to wonder.
public struct LateWords: View {
    let words: String
    let isOverPicture: Bool
    public init(words: String, isOverPicture: Bool = false) {
        self.words = words
        self.isOverPicture = isOverPicture
    }
    @Environment(\.xdiveLook) private var look
    @ViewState private var isLate = false

    public var body: some View {
        let said = Text(words).font(look.font(.headline)).foregroundStyle(look.inkColor).multilineTextAlignment(.center).contentTransition(.opacity)
        // Over a picture it stands on glass, or a bright one would swallow it.
        Group { if isOverPicture { said.padding(.horizontal, 16).padding(.vertical, 12).modifier(RoomGlass()) } else { said } }
            .opacity(isLate ? 1 : 0).blur(radius: isLate ? 0 : 6)
            .animation(.smooth(duration: 0.4), value: isLate).animation(.smooth(duration: 0.3), value: words)
            .task { try? await Task.sleep(nanoseconds: 1_200_000_000); isLate = true }
    }
}

/// The cursor on its way over the edge, to where it lands on the picture.
private struct CrossingCursor: View {
    @ObservedObject var room: LiveRoom
    @ObservedObject var place: PicturePlace

    var body: some View {
        let event = room.crossing?.event, frame = place.frame
        CursorHandoffOverlay(event: event, startedAt: room.crossing?.at,
                             targetAnchor: event.flatMap { frame.isEmpty ? nil : CGPoint(x: frame.minX + frame.width * $0.targetXNorm, y: frame.minY + frame.height * $0.targetYNorm) },
                             onComplete: { room.crossed() })
            .accessibilityHidden(true)
    }
}

/// The room is over: one line, one button.
private struct RoomOver: View {
    @ObservedObject var room: LiveRoom
    let end: RoomEnd
    @Environment(\.xdiveLook) private var look

    var body: some View {
        VStack(spacing: 32) {
            Spacer()
            HStack(spacing: 12) {
                ForEach(room.people.prefix(4)) { RingedFace(room: room, peer: $0, mood: .asleep, size: 56) }
            }
            .accessibilityHidden(true)
            Text(line).font(look.font(.display)).foregroundStyle(look.inkColor).multilineTextAlignment(.center).padding(.horizontal, 32)
            Spacer()
            RoomButton("Done") { room.transport.disconnect() }.frame(maxWidth: 360).padding(.horizontal, 32).padding(.bottom, 24)
        }
    }

    private var line: String {
        switch end {
        case .closed: "The room has ended"
        case .removed: "The host took you out of this room"
        case .gone: "This link doesn’t open a room any more"
        }
    }
}

/// A calm light of the kit's own, for an app that has none behind its screens.
struct RoomLight: View {
    @Environment(\.xdiveLook) private var look
    @Environment(\.accessibilityReduceMotion) private var isStill

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 20, paused: isStill)) { time in
            light(at: isStill ? 0 : time.date.timeIntervalSinceReferenceDate * 0.16)
        }
        .accessibilityHidden(true)
    }

    private func light(at now: Double) -> some View {
        func sway(_ by: Double) -> Float { 0.5 + Float(0.11 * sin(now + by)) }
        let ground = look.backgroundColor, warm = look.warning.withOpacity(look.isDark ? 0.3 : 0.26), cool = look.info.withOpacity(look.isDark ? 0.5 : 0.3)
        return ground.overlay {
            MeshGradient(width: 3, height: 3, points: [[0, 0], [sway(0), 0], [1, 0], [0, sway(1.4)], [sway(2.2), sway(3.1)], [1, sway(4)], [0, 1], [sway(5.2), 1], [1, 1]],
                         colors: [ground, cool, ground, warm, ground, cool, ground, warm, ground])
        }
    }
}

/// The screen of a made-up room: only for an app started to be shown.
@MainActor
enum MadeUpScreen {
    static let size = CGSize(width: 1600, height: 1000)
    static let light = SharedLight.colours(of: view.image)
    static let view: UIImageView = {
        let ink = XdiveLookTokens.warmPaper
        let picture = UIGraphicsImageRenderer(size: size).image { renderer in
            let context = renderer.cgContext
            let paper = ink.backgroundColor, sky = [ink.info.color.mix(with: paper, by: 0.25), ink.portalGlow.color.mix(with: paper, by: 0.5), ink.warning.color.mix(with: paper, by: 0.6)]
            let ground = CGGradient(colorsSpace: nil, colors: sky.map { UIColor($0).cgColor } as CFArray, locations: [0, 0.6, 1])!
            context.drawLinearGradient(ground, start: .zero, end: CGPoint(x: size.width, y: size.height), options: [])
            func window(_ frame: CGRect, _ lines: Int) {
                context.setShadow(offset: CGSize(width: 0, height: 24), blur: 60, color: UIColor(ink.shadeColor.opacity(0.35)).cgColor)
                UIColor(ink.surfaceColor).setFill()
                UIBezierPath(roundedRect: frame, cornerRadius: 24).fill()
                context.setShadow(offset: .zero, blur: 0)
                for (index, colour) in [ink.danger, ink.warning, ink.success].enumerated() {
                    UIColor(colour.color).setFill()
                    UIBezierPath(ovalIn: CGRect(x: frame.minX + 28 + CGFloat(index) * 34, y: frame.minY + 26, width: 20, height: 20)).fill()
                }
                UIColor(ink.inkColor.opacity(0.16)).setFill()
                for line in 0..<lines {
                    let width = (frame.width - 88) * [1, 0.82, 0.94, 0.6][line % 4]
                    UIBezierPath(roundedRect: CGRect(x: frame.minX + 44, y: frame.minY + 100 + CGFloat(line) * 52, width: width, height: 20), cornerRadius: 10).fill()
                }
            }
            window(CGRect(x: 130, y: 120, width: 860, height: 720), 11)
            window(CGRect(x: 880, y: 340, width: 600, height: 520), 7)
        }
        let view = UIImageView(image: picture)
        view.contentMode = .scaleAspectFill
        return view
    }()
}
#endif
