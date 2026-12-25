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
    var popover: CGRect?
    var screens = [CGRect(x: 0, y: 37, width: 1470, height: 860)]
    /// Where things are, by what they are called or the address of their screen.
    var places: [String: CGRect] = [:]
    var isCovered = false, isListening = false, answers = true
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
    func open(_ screen: String) {
        did.append("open \(screen)")
        onOpen(screen)
    }
    func press(_ target: Tour.Target) {
        did.append("press \(target.query ?? "")")
        onPress(target.query ?? "")
    }
    func write(_ text: String, into target: Tour.Target) async { did.append("write \(text)") }
    func keys(_ shortcut: String) -> [String] { shortcut == "room" ? StepBack.keys.keyCaps : Shortcut.modifierOnly([.control, .option]).keyCaps }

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

    /// One step as a person sees it: their desktop, the popover if the step is in it, the light, and what is said. Nothing opens for it.
    static func picture(_ tour: [String: Any], step: Int, on size: CGSize, desk: CGImage?, state: AppState, isDark: Bool) async -> CGImage? {
        guard let steps = tour["steps"] as? [[String: Any]], steps.indices.contains(step), let row: Tour.Step = Tour.read(steps[step]),
              let light = ShowLight(source: Bundle.xdiveApp.url(forResource: "ShowLight", withExtension: "metal")) else { return nil }
        var one = tour
        one["steps"] = [steps[step]]
        let world = SampleTour([one]), icon = CGRect(x: size.width - 292, y: 5, width: 30, height: 24)
        (world.icon, world.screens) = (icon, [CGRect(x: 0, y: 37, width: size.width, height: size.height - 37)])
        for fact in ["hands", "eyes"] { world.facts[fact] = .yes(true) }
        // The popover hangs under the icon, and its controls are where they really are.
        var hangs: (view: AnyView, frame: CGRect)?
        if row.target?.screen?.hasPrefix("screen:xdive/") == true {
            let popover = PopoverView(state: state).fixedSize(), screen = "screen:xdive/menu-bar-popover", controls = OwnControls()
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
            for name in ["Message ", "Add peer", "Peers in room", "Invite anyone to this room"] {
                world.places[name] = controls.find(name, isField: TourWords.isField(name, on: screen), on: screen)?.frame?.offsetBy(dx: frame.minX - whole.minX, dy: frame.minY - whole.minY)
            }
        }
        if row.target?.from == .cursor { world.places[row.target?.query ?? ""] = CGRect(x: size.width * 0.42, y: size.height * 0.4, width: 210, height: 58) }
        guard let first = world.first else { return nil }
        let pointer = GuideCursor(on: world), guide = TourGuide(world: world, pointer: pointer)
        pointer.begin(now: 0)
        _ = await guide.start(first, now: 0)
        var now = 0.0, lit = TourLight(guide.look, isCalm: false)
        while now < 2.6 {
            now += 1 / 30
            _ = guide.look(now: now)
            _ = pointer.fly(by: 1 / 30, now: now)
            lit.go(to: guide.light, by: 1 / 30, at: now)
        }
        func paint(_ view: some View) -> CGImage? {
            ImageRenderer(content: view.frame(width: size.width, height: size.height, alignment: .topLeading).environment(\.livingAvatarStatic, true).environment(\.colorScheme, isDark ? .dark : .light)).cgImage
        }
        let all = CGRect(origin: .zero, size: size)
        guard let space = CGColorSpace(name: CGColorSpace.sRGB), let page = CGContext(data: nil, width: Int(size.width), height: Int(size.height), bitsPerComponent: 8, bytesPerRow: 0, space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        page.interpolationQuality = .high
        let own = desk ?? paint(ShowOwnDesk(size: size, wallpaper: nil, windows: [], isDark: isDark))
        for picture in [own, hangs.flatMap { popover in paint(popover.view.offset(x: popover.frame.minX, y: popover.frame.minY)) }, light.picture(lit.picture(on: all, at: now), scale: 1), paint(GuideView.placed(pointer))] {
            if let picture { page.draw(picture, in: all) }
        }
        return page.makeImage()
    }
}
