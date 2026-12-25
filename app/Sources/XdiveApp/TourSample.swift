import AppKit
import ScreenLookMacChrome
import SwiftUI
import XdiveClient
import XdiveCore

/// A made-up screen with a made-up service behind it, for pictures of tours and for their tests. The service goes on as the real one
/// does: past every step whose condition is true.
@MainActor final class SampleTour: TourWorld {
    var facts: [String: TourFact] = ["open": .screens([]), "ais_here": .number(1), "friends_here": .number(0), "hands": .yes(true), "eyes": .yes(true), "ears": .yes(true), "drawing": .yes(false)]
    var icon: CGRect? = CGRect(x: 1180, y: 5, width: 30, height: 24)
    var popover: CGRect?, hand: CGPoint?
    var screens = [GuideScreen(all: CGRect(x: 0, y: 0, width: 1470, height: 956), free: CGRect(x: 0, y: 37, width: 1470, height: 860))]
    /// Where things are, by what they are called or the address of their screen.
    var places: [String: CGRect] = [:]
    /// What the eye takes for them, where that is more than the thing itself, and the window it is in.
    var shapes: [String: LitThing] = [:], windows: [String: LitThing] = [:]
    var isCovered = false, isListening = false, answers = true
    /// What there is to circle.
    var thing: HandThing?
    func something() async -> HandThing? { thing }
    /// What comes of a press, and of opening a screen.
    var onPress: (String) -> Void = { _ in }, onOpen: (String) -> Void = { _ in }
    private(set) var did: [String] = []
    private var steps: [[String: Any]] = [], at = 0

    /// `tours`: rows as the service keeps them.
    init(_ tours: [[String: Any]] = []) { self.tours = tours }
    var tours: [[String: Any]]
    var first: Tour? { tours.first.flatMap { Tour.read($0) } }

    func begins() { for one in ["wrote_to", "answers", "drew", "circled", "was_in_the_room"] { facts[one] = .number(0) } }
    func place(of target: Tour.Target) -> CGRect? { target.screen == "menu-bar" ? icon : (target.query ?? target.screen).flatMap { places[$0] } }
    func shape(of target: Tour.Target, at place: CGRect) -> (thing: LitThing, lit: LitThing) {
        let name = target.query ?? target.screen ?? "", thing = shapes[name] ?? LitThing(place, corner: 6)
        return (thing, windows[name] ?? thing)
    }
    func open(_ screen: String) {
        did.append("open \(screen)")
        onOpen(screen)
    }
    func press(_ target: Tour.Target) {
        did.append("press \(target.query ?? "")")
        onPress(target.query ?? "")
    }
    func write(_ text: String, into target: Tour.Target) async { did.append("write \(text)") }
    var held: NSEvent.ModifierFlags = []
    func keys(_ shortcut: String) -> [String] { ["talk": Shortcut.modifierOnly([.control, .option]), "room": StepBack.keys, "draw": Shortcut("cmd+shift+d")][shortcut]??.keyCaps ?? [] }

    func ask(_ request: [String: Any]) async -> [String: Any]? {
        guard answers else { return nil }
        if request["stop"] != nil {
            did.append("stop")
            return ["ok": true, "over": true]
        }
        if let id = request["start"] as? String {
            guard let tour = tours.first(where: { $0["id"] as? String == id }) else { return ["ok": false, "error": "There is no such tour."] }
            (steps, at) = (tour["steps"] as? [[String: Any]] ?? [], 0)
        }
        var facts = request["facts"] as? [String: Any] ?? [:], isClicked = request["go_on"] as? Bool == true
        while at < steps.count, isClicked || Self.met(steps[at]["advance_condition"] as? [String: Any] ?? [:], facts) {
            (at, isClicked) = (at + 1, false)
            for one in ["wrote_to", "answers", "drew", "circled", "was_in_the_room"] { facts[one] = nil }
        }
        return at < steps.count ? ["ok": true, "over": false, "step": steps[at], "last": at + 1 == steps.count] : ["ok": true, "over": true]
    }

    private static func met(_ condition: [String: Any], _ facts: [String: Any]) -> Bool {
        let args = condition["args"] as? [String: Any] ?? [:], of = args["of"] as? [[String: Any]] ?? []
        switch condition["op"] as? String {
        case "any-of": return of.contains { met($0, facts) }
        case "all-of": return !of.isEmpty && of.allSatisfy { met($0, facts) }
        case "owner-readback":
            let fact = facts[args["readback_ref"] as? String ?? ""]
            if let least = args["at_least"] as? Int { return (fact as? Int).map { $0 >= least } ?? false }
            if let wanted = args["required_answer_values"] as? [Bool] { return (fact as? Bool).map(wanted.contains) ?? false }
            return Set(args["required_values_present"] as? [String] ?? ["-"]).isSubset(of: fact as? [String] ?? [])
        default: return false
        }
    }

    // MARK: Pictures

    /// One step as a person sees it: their desktop, the popover if the step is in it, the light, an AI, and what is said. Nothing opens for it.
    static func picture(_ tour: [String: Any], step: Int, on size: CGSize, desk: CGImage?, state: AppState, isDark: Bool) async -> CGImage? {
        guard let steps = tour["steps"] as? [[String: Any]], steps.indices.contains(step), let row: Tour.Step = Tour.read(steps[step]),
              let light = ShowLight(source: Bundle.xdiveApp.url(forResource: "ShowLight", withExtension: "metal")) else { return nil }
        func condition(_ step: [String: Any]) -> [String: Any] { step["advance_condition"] as? [String: Any] ?? [:] }
        var one = tour, still = steps[step]
        if condition(still)["op"] as? String != "tap-next" { still["advance_condition"] = ["op": "is still to come"] }
        one["steps"] = [still]
        let world = SampleTour([one]), icon = CGRect(x: size.width - 292, y: 5, width: 30, height: 24)
        (world.icon, world.screens) = (icon, [GuideScreen(all: CGRect(origin: .zero, size: size), free: CGRect(x: 0, y: 37, width: size.width, height: size.height - 37))])
        // As many AIs as the steps before it brought, and nobody asks for anything.
        let ais = steps.prefix(step).reduce(1) { max($0, (condition($1)["args"] as? [String: Any])?["at_least"] as? Int ?? 1) }
        (state.label, state.tasks, state.actors) = (.idle, [], Array(state.actors.prefix(ais)))
        // The popover hangs under the icon, and its controls are where they really are.
        var hangs: (view: AnyView, frame: CGRect)?
        let target = row.target, name = target?.query ?? target?.screen ?? "", middle = CGRect(x: size.width * 0.42, y: size.height * 0.4, width: 210, height: 58)
        if let inside = target?.screen, inside.hasPrefix("screen:") {
            let popover = PopoverView(state: state, initialAddPeerExpanded: inside == "screen:xdive/add-peer").fixedSize(), screen = "screen:xdive/menu-bar-popover", controls = OwnControls()
            let host = AppWindows.host(screen) { popover }, window = NSWindow(contentViewController: host)
            window.isReleasedWhenClosed = false
            OwnControls.isOpen = { _ in true }
            controls.read(true)
            for _ in 0..<8 {
                host.view.layoutSubtreeIfNeeded()
                try? await Task.sleep(for: .milliseconds(40))
            }
            guard let whole = OwnControls.frame(of: screen) else { return nil }
            let frame = CGRect(x: icon.midX - whole.width / 2, y: 34, width: whole.width, height: whole.height)
            hangs = (AnyView(popover.environment(\.popoverShotStatic, true)), frame)
            world.popover = frame
            let found = target?.query == nil ? OwnControls.frame(of: inside) : controls.find(name, isField: TourWords.isField(name, on: inside), on: inside)?.frame
            world.places[name] = found?.offsetBy(dx: frame.minX - whole.minX, dy: frame.minY - whole.minY)
            let around = (found.map(OwnControls.around) ?? []).map { LitThing($0.frame.offsetBy(dx: frame.minX - whole.minX, dy: frame.minY - whole.minY), corner: $0.corner) }
            (world.shapes[name], world.windows[name]) = (around.first, around.last)
        }
        // Windows of their own aren't drawn here.
        if target != nil, world.places[name] == nil { world.places[name] = middle }
        guard let first = world.first else { return nil }
        // A file on their desktop, for xdive to go round.
        let file = HandThing(rect: CGRect(x: size.width * 0.2, y: size.height * 0.62, width: 96, height: 104), names: ["Beach.jpg"]), hand = HandMarks()
        if row.keys == "talk" { (world.thing, hand.screens) = (file, world.screens.map(\.free)) }
        let pointer = GuideCursor(on: world), guide = TourGuide(world: world, pointer: pointer)
        guide.onCircle = { hand.shows($0?.thing) }
        pointer.begin(now: 0)
        _ = await guide.start(first, now: 0)
        var now = 0.0, end = 9.0, lit = TourLight(guide.look, isCalm: false)
        // What it writes for them takes a moment of real time, and what it finds for them, too. Only then does it speak.
        while now < end {
            now += 1 / 30
            if world.thing != nil || now > 2, pointer.card == nil { try? await Task.sleep(for: .milliseconds(10)) }
            _ = guide.look(now: now)
            _ = pointer.fly(by: 1 / 30, now: now)
            hand.step(pointer: pointer.glide.current, pressed: false, isOpen: false, now: now)
            lit.go(to: guide.light, by: 1 / 30, at: now)
            if pointer.card != nil, end == 9 { end = max(2.6, now + 0.6) }
        }
        func paint(_ view: some View) -> CGImage? {
            ImageRenderer(content: view.frame(width: size.width, height: size.height, alignment: .topLeading).environment(\.livingAvatarStatic, true).environment(\.colorScheme, isDark ? .dark : .light)).cgImage
        }
        let all = CGRect(origin: .zero, size: size)
        guard let space = CGColorSpace(name: CGColorSpace.sRGB), let page = CGContext(data: nil, width: Int(size.width), height: Int(size.height), bitsPerComponent: 8, bytesPerRow: 0, space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        page.interpolationQuality = .high
        let own = desk ?? paint(ShowOwnDesk(size: size, wallpaper: nil, windows: [], isDark: isDark))
        let mark = paint(Image(nsImage: StatusIcon.image(running: false)).renderingMode(.template).foregroundStyle(.white).frame(width: icon.width, height: icon.height).offset(x: icon.minX, y: icon.minY))
        let ai = target?.from == .cursor ? paint(SampleFirstMinute.cursor(of: AIHere(name: "Juno", app: "Claude Code", says: nil, at: middle))) : nil
        let photo = world.thing.map { file in
            paint(VStack(spacing: 6) {
                Image(nsImage: NSWorkspace.shared.icon(for: .jpeg)).resizable().frame(width: 72, height: 72)
                Text(file.name).font(.system(size: 12, weight: .medium)).foregroundStyle(.white).shadow(radius: 2)
            }.frame(width: file.rect.width, height: file.rect.height).offset(x: file.rect.minX, y: file.rect.minY))
        }
        // Only where something was circled: a picture of nothing isn't empty, it shows what lay in that memory before.
        let ink = world.thing.flatMap { _ in paint(HandMarksView(hand: hand, screen: all, colour: MacLook.current.colour(pointer.look.colour, scheme: .light))) }
        func draw(_ pictures: CGImage?...) { for case let picture? in pictures { page.draw(picture, in: all) } }
        draw(own, photo ?? nil, mark, hangs.flatMap { popover in paint(popover.view.offset(x: popover.frame.minX, y: popover.frame.minY)) })
        draw(page.makeImage().flatMap { lit.dark(at: now).over($0, area: all, isDark: isDark) })
        draw(page.makeImage().flatMap { light.picture(lit.picture(on: all, at: now), over: $0, scale: 1) }, ai, ink, paint(GuideView.placed(pointer)))
        return page.makeImage()
    }
}
