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
    /// What there is to circle, and who is here.
    var thing: HandThing?, who: String? = "Juno"
    func something() async -> HandThing? { thing }
    /// What comes of what it presses or writes, and of opening a screen.
    var onPress: (String) -> Void = { _ in }, onOpen: (String) -> Void = { _ in }
    private(set) var did: [String] = []
    private var steps: [[String: Any]] = [], at = 0

    /// `tours`: rows as the service keeps them.
    init(_ tours: [[String: Any]] = []) { self.tours = tours }
    var tours: [[String: Any]]
    var first: Tour? { tours.first.flatMap { Tour.read($0) } }

    func begins() { for one in ["wrote_to", "answers", "drew", "circled", "was_in_the_room"] { facts[one] = .number(0) } }
    func place(of target: Tour.Target) -> CGRect? { target.screen == "menu-bar" ? icon : (target.query ?? target.screen).flatMap { places[$0] } }
    func shape(of target: Tour.Target, at place: CGRect) -> (thing: LitThing, all: CGRect) {
        let name = target.query ?? target.screen ?? "", thing = shapes[name] ?? LitThing(place, corner: 6)
        return (thing, windows[name]?.frame ?? thing.frame)
    }
    func name(of target: Tour.Target?) -> String? { who }
    /// The room is there at once unless it `isLate`, and gone at once unless it `flies`.
    var isVisit = false, isLate = false, flies = false
    var isRoomThere: Bool { isVisit && !isLate }
    func visit(_ isOpen: Bool) {
        did.append(isOpen ? "open the room" : "close the room")
        isVisit = isOpen || flies
    }
    func open(_ target: Tour.Target) {
        guard let screen = target.screen else { return }
        did.append("open \(screen)")
        onOpen(screen)
    }
    func press(_ target: Tour.Target) {
        did.append("press \(target.query ?? "")")
        onPress(target.query ?? "")
    }
    func write(_ text: String, into target: Tour.Target) async {
        did.append("write \(text)")
        onPress(target.query ?? "")
    }
    var held: NSEvent.ModifierFlags = []
    func keys(_ shortcut: String) -> [String] { ["talk": Shortcut.modifierOnly([.control, .option]), "room": StepBack.keys, "draw": Shortcut("cmd+shift+d")][shortcut]??.keyCaps ?? [] }

    /// What happens while the service still answers.
    var onAsk: () -> Void = {}
    func ask(_ request: [String: Any]) async -> [String: Any]? {
        onAsk()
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

    /// What is open on the made-up screen, and where everything in it is.
    private struct Open {
        var view: AnyView?, screens: [String] = [], popover: CGRect?
        var places: [String: CGRect] = [:], shapes: [String: LitThing] = [:], windows: [String: LitThing] = [:]
    }
    private var view: AnyView?
    private func shows(_ open: Open) {
        (view, popover, facts["open"]) = (open.view, open.popover, .screens(open.screens))
        (places, shapes, windows) = (open.places, open.shapes, open.windows)
    }

    private static let hanging = "screen:xdive/menu-bar-popover", inviting = "screen:xdive/invite-popover", controls = "screen:xdive/controls-popover"

    /// Lays a window out where nobody sees it, until everything in it has its place. `whole`: the screen that is to stand at `corner`.
    private static func lay(_ window: NSWindow, _ view: AnyView, whole: String, at corner: (CGSize) -> CGPoint, finding target: Tour.Target?) async -> Open? {
        let controls = OwnControls()
        window.isReleasedWhenClosed = false
        OwnControls.isOpen = { $0 === window }
        controls.read(true)
        defer { controls.read(false) }
        for _ in 0..<8 {
            window.contentView?.layoutSubtreeIfNeeded()
            try? await Task.sleep(for: .milliseconds(40))
        }
        guard let frame = OwnControls.frame(of: whole) else { return nil }
        let to = corner(frame.size)
        func here(_ one: CGRect) -> CGRect { one.offsetBy(dx: to.x - frame.minX, dy: to.y - frame.minY) }
        func here(_ one: LitThing) -> LitThing { LitThing(here(one.frame), corner: one.corner) }
        var open = Open(view: AnyView(view.offset(x: to.x, y: to.y)), screens: OwnControls.open.sorted())
        for one in open.screens {
            open.places[one] = OwnControls.frame(of: one).map(here)
            open.shapes[one] = OwnControls.shape(of: one).map(here)
            open.windows[one] = OwnControls.shape(of: whole).map(here)
        }
        if let name = target?.query, let screen = target?.screen, let found = controls.find(name, isField: TourWords.isField(name, on: screen), on: screen)?.frame {
            open.places[name] = here(found)
            open.shapes[name] = OwnControls.around(found).first.map(here) ?? LitThing(here(found), corner: min(ScreenLookControlMetrics.cornerRadius, found.height / 2))
            open.windows[name] = open.windows[whole] ?? LitThing(here(frame))
        }
        return open
    }

    /// The popover under the icon. `isAdding`: with the box that brings an AI in. `draft`: what is written in it. A still picture has
    /// nothing to blur, so it gets a ground.
    private static func popover(under icon: CGRect, _ state: AppState, isAdding: Bool = false, draft: String = "", isDark: Bool, finding target: Tour.Target?) async -> Open? {
        let popover = PopoverView(state: state, initialAddPeerExpanded: isAdding, initialInlineChatDraft: draft, initialComposerOpen: target.flatMap(TourWords.opener)?.query == "Write to anyone").fixedSize()
        let ground = PopoverBubbleShape(cornerRadius: PopoverView.cornerRadius, arrowWidth: PopoverBubbleShape.defaultArrowWidth, arrowHeight: PopoverView.arrowHeight, arrowOffsetX: nil)
            .fill(Color(white: isDark ? 0.13 : 0.95)).shadow(color: .black.opacity(0.3), radius: 18, y: 8)
        var open = await lay(NSWindow(contentViewController: AppWindows.host(hanging) { popover }), AnyView(popover.environment(\.popoverShotStatic, true).background { ground }), whole: hanging, at: { CGPoint(x: icon.midX - $0.width / 2, y: 34) }, finding: target)
        let itself = open?.places[hanging]
        open?.popover = itself
        return open
    }

    /// The card that "Controls and settings" opens, beside the popover it hangs on.
    private static func card(beside icon: CGRect, _ state: AppState, isDark: Bool, finding target: Tour.Target?) async -> Open? {
        guard let popover = await popover(under: icon, state, isDark: isDark, finding: nil), let whole = popover.popover else { return nil }
        let card = PopoverView(state: state).controlsHoverPopoverView.frame(width: 300).fixedSize()
        let ground = RoundedRectangle(cornerRadius: PopoverBubbleShape.defaultCornerRadius, style: .continuous).fill(Color(white: isDark ? 0.15 : 0.97)).shadow(color: .black.opacity(0.3), radius: 14, y: 6)
        guard var open = await lay(NSWindow(contentViewController: AppWindows.host(controls) { card }), AnyView(card.background { ground }), whole: controls,
                                   at: { CGPoint(x: whole.minX - $0.width - 8, y: whole.minY + 40) }, finding: target) else { return nil }
        let own = open.view
        open.view = AnyView(ZStack(alignment: .topLeading) { popover.view; own })
        open.popover = whole
        open.screens.append(hanging)
        return open
    }

    /// The box with the link, under the button that opens it, drawn as its window draws it.
    private static func invite(_ state: AppState, in open: Open, under name: String, isDark: Bool) -> Open? {
        guard let button = open.places[name], let popover = open.view else { return nil }
        state.surfaceShare.shareLink = "https://join.goxdive.com/r/room-4821"
        let box = InviteHoverPopoverView(surfaceShare: state.surfaceShare, roomDisplayName: state.activeRoomDisplayName, controlSocketPort: state.controlSocketPort, inviteCopied: .constant(false), showShareQRPopover: .constant(false))
        let host = NSHostingView(rootView: box.padding(8).environment(\.colorScheme, isDark ? .dark : .light))
        host.appearance = NSAppearance(named: isDark ? .darkAqua : .aqua)
        host.frame.size = host.fittingSize
        host.layoutSubtreeIfNeeded()
        guard let picture = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { return nil }
        host.cacheDisplay(in: host.bounds, to: picture)
        let size = host.bounds.size, place = CGRect(origin: CGPoint(x: button.midX - size.width / 2, y: button.maxY + 8), size: size), drawn = NSImage(size: size)
        drawn.addRepresentation(picture)
        let ground = RoundedRectangle(cornerRadius: PopoverBubbleShape.defaultCornerRadius, style: .continuous).fill(Color(white: isDark ? 0.15 : 0.97)).shadow(color: .black.opacity(0.3), radius: 14, y: 6)
        var open = open
        open.view = AnyView(ZStack(alignment: .topLeading) { popover; Image(nsImage: drawn).background { ground }.offset(x: place.minX, y: place.minY) })
        open.screens.append(inviting)
        (open.places[inviting], open.shapes[inviting], open.windows[inviting]) = (place, LitThing(place, corner: PopoverBubbleShape.defaultCornerRadius), LitThing(place.union(open.popover ?? place)))
        return open
    }

    /// One step as a person sees it: their desktop, what is open, the light, whoever is here, and what is said. Nothing opens for it.
    /// `moment`: so many seconds after it began. Nil: when its words stand there. `everybody`: the AIs there are, of which some have come.
    static func picture(_ tour: [String: Any], step: Int, at moment: Double? = nil, on size: CGSize, desk: CGImage?, state: AppState, everybody: [ActorSeen], isDark: Bool) async -> CGImage? {
        guard let steps = tour["steps"] as? [[String: Any]], steps.indices.contains(step), let row: Tour.Step = Tour.read(steps[step]),
              let light = ShowLight(source: Bundle.xdiveApp.url(forResource: "ShowLight", withExtension: "metal")) else { return nil }
        func condition(_ step: [String: Any]) -> [String: Any] { step["advance_condition"] as? [String: Any] ?? [:] }
        var one = tour, still = steps[step]
        if condition(still)["op"] as? String != "tap-next" { still["advance_condition"] = ["op": "is still to come"] }
        one["steps"] = [still]
        let world = SampleTour([one]), icon = CGRect(x: size.width - 292, y: 5, width: 30, height: 24)
        (world.icon, world.screens) = (icon, [GuideScreen(all: CGRect(origin: .zero, size: size), free: CGRect(x: 0, y: 37, width: size.width, height: size.height - 37))])
        // As many AIs as the steps before it brought, or one less than it waits for. And nobody asks for anything.
        func least(_ step: [String: Any]) -> (fact: String?, many: Int) {
            let args = condition(step)["args"] as? [String: Any]
            return (args?["readback_ref"] as? String, args?["at_least"] as? Int ?? 1)
        }
        let own = least(steps[step]), brought = steps.prefix(step).map { least($0).many }.max() ?? 1, ais = own.fact == "ais_here" ? own.many - 1 : max(brought, 1)
        (state.label, state.tasks, state.actors) = (.idle, [], Array(everybody.prefix(ais)))
        if state.peerCatalog == nil { state.peerCatalog = AppState.fallbackPeerCatalogFromLocalFiles() }
        // What is open when the step begins, and what its press opens.
        let target = row.target, name = target?.query ?? "", does = row.act?.does
        var before = Open(), after: Open?
        switch target?.screen {
        case hanging?:
            guard let open = await popover(under: icon, state, isDark: isDark, finding: target) else { return nil }
            before = open
            if does == .type { after = await popover(under: icon, state, draft: row.act?.text ?? "", isDark: isDark, finding: target) }
        case controls?:
            guard let open = await card(beside: icon, state, isDark: isDark, finding: target) else { return nil }
            before = open
            if does == .press, name == "Add an AI" { after = await popover(under: icon, state, isAdding: true, isDark: isDark, finding: nil) }
            if does == .press, name == "Invite" { after = invite(state, in: open, under: name, isDark: isDark) }
        case "menu-bar"? where does == .press: after = await popover(under: icon, state, isDark: isDark, finding: nil)
        default: break
        }
        world.shows(before)
        world.onPress = { [weak world] _ in after.map { world?.shows($0) } }
        // Whoever a step is about, and the pens, which have no dark round them.
        let look: CursorLook = MacLook.current.rows(), isFriend = target?.query == "friend"
        let said = row.waitsForAClick && target?.query == "anyone" && step > 0 ? "Here’s your opener: “Hi, I’d like to book a check-up.” Who’s your dentist?" : nil
        world.who = isFriend ? "Jen" : "Juno"
        var them = AIHere(name: world.who ?? "", app: isFriend ? nil : "Claude Code", says: said, at: CGRect(x: size.width * 0.42, y: size.height * 0.4, width: 0, height: 0), colour: isFriend ? "#EC4899" : "#7C4DFF")
        let card = SampleFirstMinute.cardSize(of: them)
        them.at.size = CGSize(width: look.card.x + card.width, height: look.card.y + card.height)
        if let name = target?.query ?? target?.screen, world.places[name] == nil {
            world.places[name] = them.at
            if target?.from == .cursor {
                world.shapes[name] = LitThing(CGRect(x: them.at.minX + look.card.x, y: them.at.minY + look.card.y, width: them.at.width - look.card.x, height: them.at.height - look.card.y), corner: look.card.cornerRadius)
                world.windows[name] = LitThing(them.at)
            }
        }
        world.isCovered = target?.screen == "drawing-bar"
        // A file on their desktop, for xdive to go round.
        let file = HandThing(rect: CGRect(x: size.width * 0.2, y: size.height * 0.62, width: 96, height: 104), names: ["Beach.jpg"]), hand = HandMarks()
        if row.keys == "talk" { (world.thing, hand.screens) = (file, world.screens.map(\.free)) }
        guard let first = world.first else { return nil }
        let pointer = GuideCursor(on: world), guide = TourGuide(world: world, pointer: pointer)
        var now = 0.0, end = moment ?? 14, isSaid = false, lit = TourLight(guide.look, isCalm: false)
        guide.onCircle = { hand.shows($0?.thing) }
        guide.onPress = { lit.ring(from: $0, far: 170, strong: 0.7, at: now) }
        pointer.begin(now: 0)
        _ = await guide.start(first, now: 0)
        // A press takes a moment of real time, and so does what it finds for them.
        while now < end {
            now += 1 / 30
            if !isSaid { try? await Task.sleep(for: .milliseconds(10)) }
            _ = guide.look(now: now)
            _ = pointer.fly(by: 1 / 30, now: now)
            hand.step(pointer: pointer.glide.current, pressed: false, isOpen: false, now: now)
            lit.go(to: guide.light, stands: guide.stage.places.lit, by: 1 / 30, at: now)
            if !isSaid, guide.stage.says != nil || pointer.card != nil { (isSaid, end) = (true, moment ?? now + 0.8) }
        }
        func paint(_ view: some View) -> CGImage? {
            ImageRenderer(content: view.frame(width: size.width, height: size.height, alignment: .topLeading).environment(\.livingAvatarStatic, true).environment(\.colorScheme, isDark ? .dark : .light)).cgImage
        }
        let all = CGRect(origin: .zero, size: size), stage = guide.stage
        guard let space = CGColorSpace(name: CGColorSpace.sRGB), let page = CGContext(data: nil, width: Int(size.width), height: Int(size.height), bitsPerComponent: 8, bytesPerRow: 0, space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        page.interpolationQuality = .high
        func draw(_ pictures: CGImage?...) { for case let picture? in pictures { page.draw(picture, in: all) } }
        // Only what is there is painted: a picture of nothing isn't empty, it shows what lay in that memory before.
        draw(desk ?? paint(ShowOwnDesk(size: size, wallpaper: nil, windows: [], isDark: isDark)))
        if let file = world.thing {
            draw(paint(VStack(spacing: 6) {
                Image(nsImage: NSWorkspace.shared.icon(for: .jpeg)).resizable().frame(width: 72, height: 72)
                Text(file.name).font(.system(size: 12, weight: .medium)).foregroundStyle(.white).shadow(radius: 2)
            }.frame(width: file.rect.width, height: file.rect.height).offset(x: file.rect.minX, y: file.rect.minY)))
        }
        draw(paint(Image(nsImage: StatusIcon.image()).renderingMode(.template).foregroundStyle(.white).frame(width: icon.width, height: icon.height).offset(x: icon.minX, y: icon.minY)))
        if let view = world.view { draw(paint(view)) }
        draw(page.makeImage().flatMap { lit.dark(at: now).over($0, area: all, isDark: isDark, atLeast: guide.look.dark) })
        draw(page.makeImage().flatMap { light.picture(lit.picture(on: all, at: now), over: $0, scale: 1) })
        if target?.from == .cursor { draw(paint(SampleFirstMinute.cursor(of: them))) }
        if world.thing != nil || !stage.keys.isEmpty { draw(paint(TourFloorView(guide: guide, hand: hand, screen: all))) }
        if stage.says != nil { draw(paint(TourWordsView(guide: guide, isStill: true).frame(width: stage.places.words.width, height: stage.places.words.height).offset(x: stage.places.words.minX, y: stage.places.words.minY))) }
        draw(paint(GuideView.placed(pointer)))
        return page.makeImage()
    }
}
