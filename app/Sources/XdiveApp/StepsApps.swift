import ScreenLookMacChrome
import SwiftUI
import XdiveClient
import XdiveCore

/// How an AI stands there at a moment: as the sign of its app, big and alone, or as a cursor that has come out from behind it, with the
/// sign small on its card.
struct SignPose: Equatable {
    /// The middle of its sign, and how big that is.
    var at: CGPoint
    var side: Double
    /// How many times as big as on a desktop its cursor is, and how far that is out. 0: behind the sign.
    var size: Double
    var out = 0.0
    var seen = 1.0
    /// How much wider than high the sign is: it gives way as it lands.
    var flat = 1.0
    /// 1: it is left out, and lies on its back.
    var down = 0.0
    /// 1: nobody needs it now, so it sleeps: its sign leans to one side, its colours are pale, and it breathes slowly.
    var rest = 0.0

    /// From the point of an arrow to the middle of the face on its card.
    private static func toFace(_ size: Double) -> CGSize {
        let card = (MacLook.current.rows() as CursorLook).card
        return CGSize(width: (card.x + card.padding + card.face / 2) * size, height: (card.y + card.height / 2) * size)
    }

    /// A cursor that points here.
    static func cursor(at tip: CGPoint, size: Double) -> SignPose {
        let far = toFace(size), look: CursorLook = MacLook.current.rows()
        return SignPose(at: CGPoint(x: tip.x + far.width, y: tip.y + far.height), side: look.card.face * size, size: size, out: 1)
    }

    /// Where its arrow points.
    var tip: CGPoint {
        let far = Self.toFace(size)
        return CGPoint(x: at.x - far.width * out, y: at.y - far.height * out)
    }

    func toward(_ to: SignPose, _ part: Double, out: Double? = nil) -> SignPose {
        SignPose(at: Show.mix(at, to.at, part), side: Show.mix(side, to.side, part), size: Show.mix(size, to.size, part), out: Show.mix(self.out, to.out, out ?? part),
                 seen: Show.mix(seen, to.seen, min(max(part, 0), 1)), flat: Show.mix(flat, to.flat, part), down: Show.mix(down, to.down, part), rest: Show.mix(rest, to.rest, part))
    }
}

/// How it gets from one pose to the next.
struct SignMove: Equatable {
    /// Out of the lamp onto the stage, where it gives way and springs back. Or its cursor comes out from behind it. Or it nods off.
    /// Everything else glides.
    enum Way { case falls, comes, nods, glides }
    var from, to: SignPose
    var began: Double
    var way: Way

    /// How long it is in the air, and how long the whole of it takes.
    static let air = 0.46
    var takes: Double {
        switch way {
        case .falls: 1.1
        case .comes: 0.8
        case .nods: 2.3
        case .glides: 0.55
        }
    }

    func pose(at time: Double) -> SignPose {
        let passed = time - began
        if passed <= 0 { return from }
        if passed >= takes { return to }
        switch way {
        case .falls:
            let part = min(passed / Self.air, 1), after = max(passed - Self.air, 0), left = exp(-after * 7)
            var pose = from.toward(to, ShowEase.out(part))
            (pose.at.x, pose.at.y) = (Show.mix(from.at.x, to.at.x, part), Show.mix(from.at.y, to.at.y, part * part))
            pose.seen = min(part * 5, 1)
            pose.flat = part < 1 ? 1 - 0.12 * part : 1 + 0.24 * left * cos(after * 24)
            if part == 1 { pose.at.y -= to.side * 0.17 * left * abs(sin(after * 12)) }
            return pose
        case .comes:
            // It draws breath, and then the arrow is there before the sign has found its place on the card.
            let breath = 0.13
            if passed < breath {
                var pose = from
                pose.side *= 1 + 0.09 * sin(passed / breath * .pi / 2)
                return pose
            }
            return from.toward(to, ShowEase.back((passed - breath) / 0.56), out: ShowEase.back((passed - breath) / 0.46))
        case .nods:
            // Its head drops, it catches itself once, and then it sleeps.
            let part = passed / takes
            if part < 0.32 { return from.toward(to, 0.5 * ShowEase.glide(part / 0.32)) }
            if part < 0.46 { return from.toward(to, 0.5 - 0.34 * ShowEase.out((part - 0.32) / 0.14)) }
            return from.toward(to, 0.16 + 0.84 * ShowEase.glide((part - 0.46) / 0.54))
        case .glides: return from.toward(to, ShowEase.swing(passed / takes))
        }
    }
}

/// The AI apps of this Mac. Their signs fall out of the lamp one after another, and look at your pointer. Touched, one says that it can
/// stay out; pressed, it lies down. As soon as one is in, its cursor comes out from behind its sign. The one that is being started
/// stands alone in the light, and at the end all that came in are round you. The one you met goes by its name, and its cursor is out.
/// Nobody needs the others yet, so they nod off behind their signs. Touched, one wakes up, and its cursor comes out.
struct StepsApps: View {
    @ObservedObject var guide: FirstMinuteGuide
    let places: StepsPlaces
    let shows: FirstMinuteGuide.Card.Shows
    /// For a picture: so long after they began to come.
    let still: Double?
    /// Where your pointer is on the stage now.
    var hand: () -> CGPoint? = { nil }

    /// What each of them does, by its app: one move after the other.
    @ViewState private var moves: [String: [SignMove]] = [:]
    @ViewState private var touched: String?
    /// How often each of them was clicked at the end.
    @ViewState private var clicked: [String: Int] = [:]
    @ViewState private var isQuiet = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    static func tint(_ app: String, at index: Int, _ look: FirstMinuteLook) -> Color {
        let more = ["#EC4899", "#38BDF8", "#F59E0B", "#12A150", "#8B5CF6"]
        return Color(hex: look.tints[app] ?? more[index % more.count])
    }

    var body: some View {
        let goals = goals, beds = beds
        TimelineView(.animation(paused: reduceMotion || still != nil || isQuiet)) { clock in
            let now = still ?? clock.date.timeIntervalSinceReferenceDate, hand = still == nil && !reduceMotion ? hand() : nil
            ZStack(alignment: .topLeading) {
                Color.clear.allowsHitTesting(false)
                ForEach(Array(guide.apps.enumerated()), id: \.element.id) { at, app in
                    let own: [SignMove] = still == nil && !reduceMotion ? moves[app.id] ?? [] :
                        Self.moves(from: nil, to: goals[app.id], at: 0, place: at, shows, lamp: lamp, isCalm: reduceMotion)
                    if let pose = Self.pose(own, at: now), pose.seen > 0 { one(app, at, pose, hand: hand, bed: beds[app.id], now: now) }
                }
            }
        }
        .transaction { if reduceMotion { $0.animation = nil } }
        .onChange(of: goals, initial: true) { _, goals in begin(goals) }
        .task(id: goals) {
            isQuiet = false
            // On the first card and on the last they look at your pointer as long as it stands there.
            guard !reduceMotion, shows != .apps, shows != .everybody, (try? await Task.sleep(for: .seconds(4))) != nil else { return }
            isQuiet = true
        }
        .task(id: shows) {
            touched = nil  // what lay under your pointer there isn't here any more
            await land()
        }
    }

    // MARK: Where they go

    private var lamp: SignPose {
        let unit = Double(places.stage.unit), all = places.stage.size
        return SignPose(at: CGPoint(x: all.width / 2, y: all.height * StepsPlaces.lamp), side: 16 * unit, size: unit, seen: 0)
    }

    /// Where everybody is to be, by app.
    private var goals: [String: SignPose] {
        let apps = guide.apps, names = apps.map(\.name), isIn = { (app: AIApp) in guide.joined.contains(app.id) }
        var goals = Dictionary(uniqueKeysWithValues: apps.map { ($0.id, lamp) })
        switch shows {
        case .apps:
            let signs = places.signs(names), (tips, size) = places.apps(names)
            for (at, app) in apps.enumerated() {
                var sign = signs[at]
                sign.down = guide.leftOut.contains(app.id) ? 1 : 0
                sign.rest = isNotFirst(app) && touched != app.id ? 1 : 0
                goals[app.id] = isIn(app) ? .cursor(at: tips[at], size: size) : sign
            }
        case .app(let id):
            if let app = apps.first(where: { $0.id == id }) { goals[id] = places.signs([app.name])[0] }
        case .everybody:
            for one in round { goals[one.app.id] = met(one.app) != nil || touched == one.app.id ? .cursor(at: one.tip, size: one.size) : places.asleep(one.app.name, at: one.tip, size: one.size) }
        default:
            // Whoever was called is here: its own cursor comes out of the sign that stood there for it.
            if let ai = guide.look.lights["hi"]?.ai, let face = guide.face(size: ai.size), let id = guide.met?.appId, goals[id] != nil {
                let size = Double(ai.size) * Double(places.stage.unit)
                goals[id] = SignPose(at: face, side: 30 * size, size: size, seen: 0)
            }
        }
        return goals
    }

    /// All that came in, round you at the end, and where the arrow of each points when it is out.
    private var round: [(app: AIApp, tip: CGPoint, size: Double)] {
        let there = guide.apps.filter { guide.joined.contains($0.id) }, (tips, size) = places.round(there.map(called))
        return zip(there, tips).map { ($0, $1, size) }
    }

    /// Where each of those that sleep can be touched. It stays the same while one wakes up under your pointer.
    private var beds: [String: CGRect] {
        guard shows == .everybody else { return [:] }
        return Dictionary(uniqueKeysWithValues: round.filter { met($0.app) == nil }.map { ($0.app.id, places.bed($0.app.name, at: $0.tip, size: $0.size)) })
    }

    /// The moves that bring one of them from where it is to where it is to be. `place`: which one it is, since they come one by one.
    static func moves(from: SignPose?, to goal: SignPose?, at now: Double, place: Int, _ shows: FirstMinuteGuide.Card.Shows, lamp: SignPose, isCalm: Bool) -> [SignMove] {
        guard let goal else { return [] }
        if isCalm { return [SignMove(from: goal, to: goal, began: now, way: .glides)] }
        var from = from ?? lamp
        if goal.rest > from.rest {
            // It is awake as it comes. Then nobody wants anything from it, and one after the other nods off.
            var awake = goal
            awake.rest = from.rest
            let comes = from == awake ? [] : moves(from: from, to: awake, at: now, place: place, shows, lamp: lamp, isCalm: false)
            var nods = now + 0.6
            if let last = comes.last { nods = last.began + last.takes + 0.8 + 0.3 * Double(place) }
            return comes + [SignMove(from: awake, to: goal, began: nods, way: .nods)]
        }
        guard from.seen == 0, goal.seen > 0 else { return [SignMove(from: from, to: goal, began: now, way: goal.out > from.out && [.apps, .everybody].contains(shows) ? .comes : .glides)] }
        guard shows == .apps else {
            from.out = goal.out
            return [SignMove(from: from, to: goal, began: now + Double(place) * again, way: goal.out > 0 ? .glides : .falls)]
        }
        let falls = now + starts + Double(place) * each
        guard goal.out > 0 else { return [SignMove(from: from, to: goal, began: falls, way: .falls)] }
        // It has been in before: it lands as its sign, too, and its cursor comes out by itself.
        var sign = goal
        (sign.at, sign.side, sign.out) = (CGPoint(x: goal.at.x, y: goal.at.y - 18 * goal.size), 62 * goal.size, 0)
        return [SignMove(from: from, to: sign, began: falls, way: .falls), SignMove(from: sign, to: goal, began: falls + 0.95, way: .comes)]
    }
    /// The first one falls after so many seconds, and the next ones so much later each. At the end they are known, so it goes quicker.
    static let starts = 0.35, each = 0.34, again = 0.16

    static func pose(_ moves: [SignMove], at now: Double) -> SignPose? { (moves.last { $0.began <= now } ?? moves.first)?.pose(at: now) }

    private func begin(_ goals: [String: SignPose]) {
        let now = Date.timeIntervalSinceReferenceDate
        for (at, app) in guide.apps.enumerated() where moves[app.id]?.last?.to != goals[app.id] {
            moves[app.id] = Self.moves(from: Self.pose(moves[app.id] ?? [], at: now), to: goals[app.id], at: now, place: at, shows, lamp: lamp, isCalm: reduceMotion)
        }
    }

    /// Each one is heard as it lands.
    private func land() async {
        guard shows == .apps || shows == .everybody, still == nil, !reduceMotion else { return }
        let began = ContinuousClock.now, beds = beds
        for (at, app) in guide.apps.enumerated() where shows == .apps || beds[app.id] != nil {
            let falls = shows == .apps ? Self.starts + Double(at) * Self.each : Double(at) * Self.again
            guard (try? await Task.sleep(until: began + .seconds(falls + SignMove.air), clock: .continuous)) != nil else { return }
            guide.onSign?(app.id, .lands)
        }
    }

    // MARK: How they look

    /// There is none here yet, and another one was chosen to come first. It sleeps until your pointer is on it.
    private func isNotFirst(_ app: AIApp) -> Bool { guide.first.map { $0.id != app.id } ?? false }

    /// The AI they met is somebody by now.
    private func met(_ app: AIApp) -> AIHere? { shows == .everybody ? guide.met.flatMap { $0.appId == app.id ? $0 : nil } : nil }
    private func called(_ app: AIApp) -> String { met(app)?.name ?? app.name }

    private func one(_ app: AIApp, _ at: Int, _ pose: SignPose, hand: CGPoint?, bed: CGRect?, now: Double) -> some View {
        let isIn = guide.joined.contains(app.id), isLeft = guide.leftOut.contains(app.id), isTouched = touched == app.id && shows == .apps && !isIn && !guide.isBusy
        let look: CursorLook = MacLook.current.rows(), tint = met(app)?.colour.map { Color(hex: $0) } ?? Self.tint(app.id, at: at, guide.look), turns = Self.turns(from: pose, to: hand)
        let plays: MotionCall? = bed != nil ? (touched == app.id ? MotionCall("hop", run: clicked[app.id] ?? 0) : nil) : shows == .everybody ? MotionCall("wave") : isIn ? MotionCall("hop") : nil
        var pointer = CursorPointer(colour: tint, plays: plays, clicks: clicked[app.id] ?? (isIn && shows == .apps ? 1 : 0))
        pointer.turn = turns.arrow + 50 * (1 - min(pose.out, 1))
        // Asleep it leans away from you, and breathes slowly, each in its own time.
        let awake = 1 - pose.rest, side: Double = pose.at.x < places.middle.x ? -1 : 1, leans = side * 15 * pose.rest
        let breath: Double = reduceMotion || still != nil ? 0 : pose.rest * sin(now * 1.5 + Double(at) * 1.9)
        let text = 9.5 * pose.size, alone = 1 - min(pose.out * 2.5, 1)
        let isOut = isLeft || isNotFirst(app), sign = guide.look.sign, says = guide.first != nil ? sign.choose : isLeft ? sign.take : sign.leave
        return ZStack(alignment: .topLeading) {
            Ellipse().fill(.black.opacity(0.5)).frame(width: pose.side * 0.72, height: pose.side * 0.1).blur(radius: pose.side * 0.05)
                .position(x: pose.at.x, y: pose.at.y + pose.side * 0.54).opacity(alone * (1 - pose.down))
            CursorWithCard(pointer: pointer, card: CursorCard(name: called(app), open: pose.out > 0.5, faceWidth: look.card.face * pose.size, light: tint) { Color.clear }, size: pose.size)
                .scaleEffect(0.25 + 0.75 * min(pose.out, 1), anchor: .topLeading)
                .position(pose.tip)
                .opacity(min(max(pose.out, 0) * 8, 1))
            // Whoever they met has the face they know by now.
            Group {
                if let met = met(app) { ActorIdentityStack(actorId: met.name, size: pose.side, showsLogos: false) } else { AppSign(app: app, side: pose.side) }
            }
            .rotation3DEffect(.degrees(turns.sign.far * alone * awake), axis: turns.sign.axis, perspective: 0.6)
            .rotationEffect(.degrees(leans))
            .scaleEffect(1 + 0.025 * breath)
            .saturation(0.25 + 0.75 * awake)
            .brightness(-0.22 * pose.rest)
            .rotation3DEffect(.degrees(68 * pose.down), axis: (x: 1, y: 0, z: 0), anchor: .bottom, perspective: 0.5)
            .scaleEffect(x: pose.flat, y: 1 / pose.flat, anchor: .bottom)
            .shadow(color: .black.opacity(0.35 * alone), radius: 10 * pose.size, y: 4 * pose.size)
            .plays(isAlone(app) ? MotionCall("breathe", run: Int(Date.timeIntervalSinceReferenceDate / 3.1)) : isTouched ? MotionCall("hop", much: 0.6) : nil, light: tint)
            .position(pose.at)
            VStack(spacing: 2 * pose.size) {
                Text(app.name).font(.system(size: text, weight: .semibold)).foregroundStyle(.white.opacity(isLeft ? 0.5 : 0.55 + 0.45 * awake))
                Text(says).font(.system(size: text * 0.72, weight: .medium)).foregroundStyle(.white.opacity(0.7))
                    .opacity(isTouched ? 1 : 0).offset(y: isTouched ? 0 : -3 * pose.size).animation(.smooth(duration: 0.18), value: isTouched)
            }
            .fixedSize()
            .shadow(color: .black.opacity(0.6), radius: 6, y: 1)
            .position(x: pose.at.x, y: pose.at.y + pose.side / 2 + 17 * pose.size)
            .opacity(alone)
            if shows == .apps, !isIn {
                Button { guide.leave(app) } label: { Color.clear.contentShape(Rectangle()) }
                    .buttonStyle(.plain)
                    .onHover { touch(app, $0) }
                    .frame(width: pose.side, height: pose.side * 1.3)
                    .position(x: pose.at.x, y: pose.at.y + pose.side * 0.15)
                    .disabled(guide.isBusy)
                    .accessibilityLabel(isLeft ? "\(app.name) stays out" : app.name)
                    .accessibilityHint(says)
                    .accessibilityAddTraits(isOut ? [] : .isSelected)
            }
            if let bed {
                Button {
                    touch(app, true)
                    clicked[app.id, default: 0] += 1
                    guide.onSign?(app.id, .pressed)
                } label: { Color.clear.contentShape(Rectangle()) }
                    .buttonStyle(.plain)
                    .onHover { touch(app, $0) }
                    .frame(width: bed.width, height: bed.height)
                    .position(x: bed.midX, y: bed.midY)
                    .accessibilityLabel(guide.look.sign.wake.replacingOccurrences(of: "{app}", with: app.name))
                    .accessibilityAddTraits(touched == app.id ? .isSelected : [])
            }
        }
        .environment(\.motionMoment, still == nil ? nil : 0)
        .opacity(pose.seen)
    }

    private func touch(_ app: AIApp, _ isOver: Bool) {
        if isOver {
            guard touched != app.id else { return }
            touched = app.id
            if !guide.isBusy { guide.onSign?(app.id, .touched) }
        } else if touched == app.id { touched = nil }
    }

    private func isAlone(_ app: AIApp) -> Bool { shows == .app(app.id) }

    /// It looks at your pointer: a sign turns its face there, an arrow leans that way. Right over it a sign looks straight at you.
    static func turns(from pose: SignPose, to hand: CGPoint?) -> (sign: (far: Double, axis: (x: CGFloat, y: CGFloat, z: CGFloat)), arrow: Double) {
        guard let hand else { return ((0, (0, 1, 0)), 0) }
        let (x, y) = (hand.x - pose.at.x, hand.y - pose.at.y), far = max(hypot(x, y), 0.001), edge = pose.side / 2
        let much = far < edge ? sin(far / edge * .pi / 2) : 0.45 + 0.55 * exp(-(far - edge) / (4 * edge))
        // An arrow points up to the left when it rests.
        let tip = pose.tip, away = atan2(hand.y - tip.y, hand.x - tip.x) + 0.75 * .pi
        return ((26 * much, (-y / far, x / far, 0)), 14 * sin(away))
    }

}

/// The sign of an AI app: its logo on enamel.
struct AppSign: View {
    let app: AIApp
    let side: Double

    var body: some View {
        ZStack {
            Circle().fill(LinearGradient(colors: [.white, Color(white: 0.9)], startPoint: .top, endPoint: .bottom))
            ProviderLogoView(provider: app.id, maker: app.maker, size: side * 0.66).environment(\.colorScheme, .light)
        }
        .frame(width: side, height: side)
    }
}
