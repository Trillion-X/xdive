import AppKit
import QuartzCore
import ScreenLookMacChrome
import SwiftUI
import Testing
@testable import XdiveApp
@testable import XdiveClient
@testable import XdiveCore

/// App and client each have one, and a file that sees both has to say which.
private typealias ViewState<Value> = State<Value>

// The person's order in the real menu, in a window that is never on the screen: dragged with the events a mouse makes,
// looked at in pictures, and measured. A speed is only judged when these run alone, see `ActorListScrollTests.swift`:
//   XDIVE_ALONE=1 sh scripts/test.sh --filter AIListScreenTests
private let isAlone = ProcessInfo.processInfo.environment["XDIVE_ALONE"] == "1"
private let pictures = ProcessInfo.processInfo.environment["XDIVE_WORLD_PICTURES"]

private final class UnseenWindow: NSWindow {
    override var occlusionState: NSWindow.OcclusionState { .visible }
    override var isKeyWindow: Bool { true }
    override var canBecomeKey: Bool { true }
    override func constrainFrameRect(_ frame: NSRect, to screen: NSScreen?) -> NSRect { frame }
}

private func threadMs() -> Double { Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)) / 1e6 }

/// How long the main thread works each time before it is free again. While it works, no picture can come: one turn longer
/// than 16.7 ms is a picture that is missing. The time is the thread's own, so another busy program doesn't count.
@MainActor private final class Turns {
    private(set) var all: [Double] = []
    private var began: Double?
    private var watching: CFRunLoopObserver?

    func start() {
        let wakes = CFRunLoopActivity.afterWaiting.rawValue, rests = CFRunLoopActivity.beforeWaiting.rawValue
        // Last of all before it rests, so that the drawing is in it.
        watching = CFRunLoopObserverCreateWithHandler(nil, wakes | rests, true, CFIndex.max) { [weak self] _, now in
            MainActor.assumeIsolated {
                guard let self else { return }
                if now == .afterWaiting { self.began = threadMs() } else if let began = self.began {
                    self.all.append(threadMs() - began)
                    self.began = nil
                }
            }
        }
        CFRunLoopAddObserver(CFRunLoopGetMain(), watching, .commonModes)
    }

    func stop() -> [Double] {
        CFRunLoopRemoveObserver(CFRunLoopGetMain(), watching, .commonModes)
        return all.sorted()
    }
}

private func found<Kind: NSView>(_ kind: Kind.Type, in view: NSView?) -> [Kind] {
    guard let view else { return [] }
    return [view as? Kind].compactMap { $0 } + view.subviews.flatMap { found(kind, in: $0) }
}

private enum Made {
    static let names = ["Ada", "Boris", "Cleo", "Dune", "Echo", "Fern", "Gus", "Halo", "Iris", "Juno", "Kit", "Lumen", "Moss", "Nova"]
    static let titles = ["Fix the login page", "Write the launch email for the spring release", "Tidy the tests",
                         "Why the build is slow on Tuesdays", "Plan", "Review the payment webhooks and retries", "Draw the onboarding art"]
    static let doing = ["Reading", nil, "Editing code", nil, nil, "Running tests", nil]

    static func ai(_ i: Int, room: String = "main") -> ActorSeen {
        var one = ActorSeen(
            id: String(format: "seat:%03d", i), name: i < names.count ? names[i] : "\(names[i % names.count]) \(i / names.count + 1)",
            voice: nil, working_on: doing[i % doing.count], speaking: false, provider: ["anthropic", "openai", "gemini"][i % 3], on_call: true,
            sessionTitle: titles[i % titles.count], lifecycle: "idle_ready", sessionId: "chat-\(i)", harnessId: ["claude-code", "codex", "t3-code"][i % 3]
        )
        one.roomID = room
        return one
    }

    static func ais(_ count: Int, onCall: Bool = true) -> [ActorSeen] {
        (0..<count).map { i in
            var actor = ai(i)
            actor.on_call = onCall
            return actor
        }
    }
}

@MainActor private func key(_ i: Int) -> String { AIList.key(of: Made.ai(i)) }

/// A click on an AI opens the microphone. In a test it is never a real one.
private final class PretendMic: MicrophoneStreaming {
    var onChunk: ((Data) -> Void)?
    var onLevel: ((Double) -> Void)?
    var deviceID: UInt32?
    private(set) var isOpen = false
    func start() throws { isOpen = true }
    func stop() { isOpen = false }
}

@MainActor private final class Stage {
    let state: AppState
    let mic = PretendMic()
    let service = ListService()
    let window: UnseenWindow
    /// What this menu draws, and no other.
    let probe = DrawProbe()
    private let suite: String
    private let hoverGroup = ScreenLookHoverPopoverGroup.xdive()
    /// Whom a click chose to talk to, each time.
    var targets: [[String]] { chosen.targets }
    var follows: [[String]] { chosen.follows }
    var toldEverybody: Bool { chosen.toldEverybody }
    private final class Chosen {
        var targets: [[String]] = []
        var follows: [[String]] = []
        var toldEverybody = false
    }

    // The arranged list owns the two reorder lanes. The popover's People directory presents presence and group previews.
    private struct WithBindings: View {
        @ObservedObject var state: AppState
        let chosen: Chosen
        let listen: Bool
        let width: CGFloat
        @ViewState private var focus: String?
        @ViewState private var targets: [String] = []

        private var place: AIList.Place { state.showsAllRooms ? .allRooms : .room(state.activeRoomID) }

        var body: some View {
            GivesWay(most: AIRoomsMeasure.most) {
                OrganizedActorsView(
                    actors: state.liveAgents, list: state.aiList,
                    rooms: state.showsAllRooms ? Dictionary(uniqueKeysWithValues: state.rooms.map { ($0.id, $0) }) : [:],
                    isFiltered: true, width: width, onGoToRoom: { state.goToRoom($0.id) },
                    focusedActorID: $focus, targetedActorIDs: $targets,
                    onSelectTargets: { ids in
                        if listen {
                            chosen.targets.append(ids)
                        } else {
                            state.saveAudience(state.aiList.told(ids))
                            if !state.isReplayedInput() { state.talk(with: state.aiList.toTalkWith(ids)) }
                        }
                    },
                    opensMicrophone: { !listen && state.aPressOpensTheMicrophone },
                    onFollow: { if listen { chosen.follows.append($0) } }
                )
                .environment(\.popoverLookOverride, PopoverLookStore.standardID)
            }
            .frame(width: width)
            .onChange(of: place, initial: true) { _, next in state.aiList.go(to: next) }
            .onChange(of: state.liveAgents, initial: true) { _, actors in state.aiList.know(actors) }
        }
    }
    private let chosen = Chosen()
    var list: AIList { state.aiList }

    init(_ ais: [ActorSeen], still: Bool = true, dark: Bool = false, width: CGFloat? = nil, listen: Bool = false, composer: Bool = false, arrange: (ListService) -> Void = { _ in }) async throws {
        _ = NSApplication.shared
        UserDefaults.standard.register(defaults: ["NSAutoFillHeuristicsEnabled": false])
        suite = "ai.xdive.ai-list-screen-tests.\(UUID().uuidString)"
        let state = AppState(store: try #require(UserDefaults(suiteName: suite)), mic: mic)
        state.keyIsSaved = { _ in true }
        state.decisionsTransport = { _ in throw URLError(.cannotConnectToHost) }
        state.status = .connected
        state.onSoundCue = { _ in }
        arrange(service)
        state.controlSocketSend = { [service, chosen] _, request, _ in
            if request["op"] as? String == "set_targeted_actors" {
                let ids = request["targeted_actor_ids"] as? [String] ?? []
                if !listen { chosen.targets.append(ids) }
                if ids.isEmpty && request["nobody"] as? Bool != true { chosen.toldEverybody = true }
                return ["ok": true]
            }
            guard (request["op"] as? String)?.hasPrefix("lists_") == true else { throw URLError(.cannotConnectToHost) }
            return try await service.send(request)
        }
        state.rooms = [RoomSummary(id: "main", name: "Main", peerCount: ais.count), RoomSummary(id: "studio", name: "Studio", peerCount: 2)]
        state.actors = ais
        self.state = state
        service.hears.append(state.aiList)
        let callbacks = chosen, group = hoverGroup
        group.ordersPanelFront = false
        group.coldDwellMs = 0
        let view = Group {
            if composer {
                PopoverView(state: state, hoverGroup: group, maximumHeight: 937,
                            initialComposerOpen: true, preferredWidth: width)
            } else {
                WithBindings(state: state, chosen: callbacks, listen: listen, width: (width ?? PopoverView.fixedWidth) - 32)
            }
        }
            .environment(\.drawProbe, probe)
            .environment(\.avatarStyleOverride, AvatarStylePreference(rawValue: "illustrated-character"))
            .environment(\.livingAvatarStatic, still)
        let host = NSHostingController(rootView: AnyView(view))
        host.sizingOptions = [.preferredContentSize]
        window = UnseenWindow(contentViewController: host)
        window.styleMask = [.borderless]
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        window.setFrameOrigin(NSPoint(x: -30000, y: -30000))
        // How the list goes along near its ends depends on the clock. A test that names a place wants it to hold still.
        if still {
            var look: ReorderLook = MacLook.current.rows()
            look.speed = 0
            for drag in [state.aiList.names, state.aiList.lines] { drag.look = { look } }
        }
        draw()
        state.setPopoverOpen(true)
        try await wait(500)
        await state.aiList.settled()
        try await wait(500)
    }

    func draw() {
        window.layoutIfNeeded()
        window.displayIfNeeded()
        CATransaction.flush()
    }

    func wait(_ ms: Int) async throws {
        try await Task.sleep(for: .milliseconds(ms))
        draw()
    }

    func close() {
        listening.removeAll()
        hoverGroup.dismissAll()
        state.setPopoverOpen(false)
        window.orderOut(nil)
        window.contentViewController = nil
        UserDefaults().removePersistentDomain(forName: suite)
    }

    // The names are on the left. The open group's lines have their own listener on the right.
    private var listeners: [ReorderListener] {
        found(ReorderListener.self, in: window.contentView).filter { $0.axis == .vertical }.sorted {
            $0.convert($0.bounds, to: nil).minX < $1.convert($1.bounds, to: nil).minX
        }
    }

    var sight: ReorderListener? { listeners.first }

    func point(_ id: String, _ share: CGFloat = 0.5, across: CGFloat = 72) throws -> CGPoint {
        let right = list.inside != nil && list.lines.rows.contains { $0.id == id }
        let sight = try #require(right ? listeners.dropFirst().first : self.sight)
        let drag = right ? list.lines : list.names
        let now = drag.now
        let spots = ReorderSpots(
            rows: ReorderDrag.rest(of: drag.rows, without: now?.ids ?? []), held: now?.length ?? 0, spacing: 0, beside: 0.3
        )
        let index = try #require(spots.rows.firstIndex { $0.id == id }, "Looking for \(id) among \(spots.rows.map(\.id))")
        let along = spots.starts(gap: now?.gap ?? -1)[index] + spots.rows[index].length * share
        return sight.convert(CGPoint(x: across, y: along), to: nil)
    }

    /// The actual face SwiftUI drew, independently of the drag's hit test.
    func face(_ i: Int) throws -> CGPoint {
        let box = try #require(probe.places[Made.ai(i).id]?())
        return window.convertPoint(fromScreen: CGPoint(x: box.midX, y: CGDisplayBounds(CGMainDisplayID()).height - box.midY))
    }

    private var listening: [ReorderListener] = []

    func mouse(_ type: NSEvent.EventType, _ point: CGPoint) throws {
        let event = try #require(NSEvent.mouseEvent(
            with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
            context: nil, eventNumber: 0, clickCount: 1, pressure: type == .leftMouseUp ? 0 : 1
        ))
        // As the app does it: the drag hears it first, the window gets what is left.
        if type == .leftMouseDown { listening = listeners }
        var left = event
        for listener in listening {
            guard let next = listener.hear(left) else { return }
            left = next
        }
        guard let view = window.contentView else { return }
        if window.isVisible { return window.sendEvent(left) }
        // A window that is never shown passes nothing on, so the view under the pointer gets a drag's events from here.
        switch type {
        case .leftMouseDown:
            under = view.hitTest(view.superview?.convert(point, from: nil) ?? point)
            under?.mouseDown(with: left)
        case .leftMouseDragged: under?.mouseDragged(with: left)
        default:
            under?.mouseUp(with: left)
            under = nil
        }
    }
    private var under: NSView?

    /// A click the way macOS brings it. From macOS 27 on SwiftUI hears none that is handed to the view itself, so for
    /// this long the window is there for real. It lies outside every display.
    func press(_ point: CGPoint) async throws {
        try #require(NSScreen.screens.allSatisfy { !$0.frame.intersects(window.frame) })
        window.orderFrontRegardless()
        try mouse(.leftMouseDown, point)
        try await wait(30)
        try mouse(.leftMouseUp, point)
        window.orderOut(nil)
        try await wait(400)
        await list.settled()
        try await wait(300)
    }

    /// Everything a click needs before somebody can talk: the yes, the permissions and a service that is there.
    func letsYouTalk() {
        state.consent = Disclosure.Consent(accepted: Set(state.recipients))
        state.startAudioWatch = { _ in {} }
        state.readPermissions = { .init(screenRecording: true, accessibility: true, microphone: .allowed) }
        state.recordReadiness = { _ in }
        state.overlay.opensWindows = false
        state.isReplayedInput = { false }  // other tests run beside this one, and there an AI may be pressing
        state.session = ClientSession(config: SessionConfig(), overlay: state.overlay)
        state.wire(state.session!)
    }

    /// The composer stays in the pill while People opens in its own window.
    private func peopleWindow() async throws -> NSWindow {
        try XdiveAppTests.press("People", in: window.contentView)
        try await wait(100)
        try #require(hoverGroup.activeID == "people")
        return try #require(NSApp.windows.compactMap { $0 as? ScreenLookHoverPopoverPanel }.first {
            !$0.ordersFront && $0.triggerScreenRect.intersects(window.frame)
        })
    }

    func openPeople(in panel: NSWindow? = nil) throws {
        let view = (panel ?? window).contentView
        let label = try #require(labels(in: view).first { $0.hasPrefix("Choose who to talk to. ") })
        try XdiveAppTests.press(label, in: view)
    }

    /// Presses an AI through the People panel's accessibility action.
    func choose(_ i: Int, waitingFor line: String? = nil) async throws {
        try await withAScreenReader {
            defer { hoverGroup.dismissAll() }
            let panel = try await peopleWindow()
            try await settle(panel)
            try XdiveAppTests.press(Made.ai(i).name, in: panel.contentView, allowingDetail: true)
            guard let line else { return try await wait(400) }
            // The press, the saved choice and the new accessibility label arrive on separate turns.
            let until = ContinuousClock.now + .seconds(2)
            while ContinuousClock.now < until && (targets.last != [Made.ai(i).id] || !says(line)) {
                try await wait(20)
            }
        }
    }

    /// The service took this row of its table.
    func takes(_ row: String) async throws {
        state.handleRawSessionEnvelope(Envelope(type: "audio.mode.updated", ts: 0, data: ["mode": .string(row)]))
        try await wait(300)
    }

    func hears(_ words: String) async throws {
        state.session?.handle(Envelope(type: EventType.liveTranscript, ts: 0, data: ["role": "user", "text": .string(words), "final": false]))
        try await wait(100)
    }

    /// What stands in the message box, or in the place of its words.
    var box: NSTextField? { found(NSTextField.self, in: window.contentView).first }
    func says(_ words: String) -> Bool { labels(in: window.contentView).contains(words) }

    /// Unfinished words are drawn over the empty field and deliberately hidden from accessibility.
    /// A short prompt leaves the right half blank. A long sentence fills it.
    func endOfLine() throws -> [CGFloat] {
        let field = try #require(box), view = try #require(window.contentView)
        let frame = field.convert(field.bounds, to: view)
        let end = CGRect(x: frame.midX, y: frame.minY, width: frame.width / 2, height: frame.height).integral
        let image = try #require(view.bitmapImageRepForCachingDisplay(in: end))
        view.cacheDisplay(in: end, to: image)
        var pixels: [CGFloat] = []
        for y in 0 ..< image.pixelsHigh {
            for x in 0 ..< image.pixelsWide {
                pixels.append(image.colorAt(x: x, y: y)?.usingColorSpace(.deviceGray)?.whiteComponent ?? 0)
            }
        }
        return pixels
    }

    func type(_ words: String) async throws {
        let box = try #require(box)
        window.makeFirstResponder(box)
        try #require(window.firstResponder as? NSTextView).insertText(words, replacementRange: NSRange(location: NSNotFound, length: 0))
        try await wait(300)
    }

    func take(_ id: String, _ share: CGFloat = 0.5) async throws -> CGPoint {
        let from = try point(id, share)
        try mouse(.leftMouseDown, from)
        try await wait(20)
        return from
    }

    /// Along a straight line, as a hand would, and where that ends. The menu hangs from its top and grows a line longer on
    /// the way, and a window counts from its bottom.
    @discardableResult
    func drag(from: CGPoint, to: CGPoint, steps: Int = 24) async throws -> CGPoint {
        let height = window.frame.height
        for step in 1...steps {
            let share = CGFloat(step) / CGFloat(steps)
            try mouse(.leftMouseDragged, CGPoint(x: from.x + (to.x - from.x) * share, y: from.y + (to.y - from.y) * share + window.frame.height - height))
            try await wait(8)
        }
        return CGPoint(x: to.x, y: to.y + window.frame.height - height)
    }

    /// Takes one and goes with it to another. On the way the others move, so it looks again where that one is now.
    @discardableResult
    func carry(_ id: String, to target: String, _ share: CGFloat = 0.5) async throws -> CGPoint {
        let from = try await take(id)
        let first = try point(target, share)
        var at = try await drag(from: from, to: first)
        let held = [list.names, list.lines].compactMap { $0.now?.id }
        let areas = listening.map { $0.convert($0.visibleRect, to: nil) }
        try #require(held == [id], "Pressed at \(from) in \(areas)")
        for _ in 0..<3 {
            try await wait(60)
            let now = try point(target, share)
            if abs(now.x - at.x) + abs(now.y - at.y) < 1 { break }
            at = try await drag(from: at, to: now, steps: 8)
        }
        return at
    }

    func letGo(_ point: CGPoint) async throws {
        try mouse(.leftMouseUp, point)
        try await wait(500)
        await list.settled()
        try await wait(400)
    }

    func picture(_ name: String) throws {
        guard let pictures, let view = window.contentView else { return }
        draw()
        let bitmap = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        window.effectiveAppearance.performAsCurrentDrawingAppearance { view.cacheDisplay(in: view.bounds, to: bitmap) }
        try #require(bitmap.representation(using: .png, properties: [:])).write(to: URL(fileURLWithPath: "\(pictures)/\(name).png"))
    }
}

@MainActor private func twoGroups(_ service: ListService, room: String = "main") {
    let id = room == "main" ? "ais-main" : "ais"
    var all = AIArrangement((0..<14).map { ListRow(id: key($0), isGroup: false) })
    all.group([key(3), key(4), key(5), key(6)], as: ListRow(id: "g100", isGroup: true, name: "Launch", colour: "#7C4DFF", icon: "sparkles"))
    all.group([key(8), key(9)], as: ListRow(id: "g101", isGroup: true, name: "Research", colour: "#14A5A5", icon: "book.fill"))
    all.move(["g100", "g101"], to: .before(key(0)))
    all.change([key(1)]) { $0.isPinned = true }
    service.lists[id] = all
}

// In there, because both measure the main thread and so must never run at the same time.
extension ActorListScrollTests {
@Suite(.serialized) @MainActor struct AIListScreenTests {
    private func order(_ stage: Stage) -> [String] { stage.list.arrangement.rows.map(\.id) }

    @Test func aClickIsStillAClick() async throws {
        let stage = try await Stage(Made.ais(6))
        defer { stage.close() }
        let before = order(stage)
        try await stage.press(try stage.point(key(1), 0.7))
        #expect(order(stage) == before && stage.list.names.now == nil)
        #expect(stage.targets == [[Made.ai(1).id]], "it chooses whom to talk to, as before")
        try await stage.press(try stage.point(key(1)))
        #expect(stage.targets == [[Made.ai(1).id], []])
    }

    /// The press that let her go left the microphone open, and the whole group heard what came next.
    @Test func lettingOneOfAGroupGoClosesTheMicrophone() async throws {
        let stage = try await Stage(Made.ais(7)) { twoGroups($0) }
        defer { stage.close() }
        let state = stage.state
        state.consent = Disclosure.Consent(accepted: Set(state.recipients))
        state.readPermissions = { .init(screenRecording: true, accessibility: true, microphone: .allowed) }
        state.isReplayedInput = { false }
        state.startAudioWatch = { _ in {} }
        state.recordReadiness = { _ in }
        state.schedulePermissionCheck = { _ in }
        state.overlay.opensWindows = false
        state.talkModes = [TalkMode(id: "hold", name: "Hold to talk", starts: [.keyDown], stops: [.keyUp])]
        // Without a service there is nobody to open the microphone for.
        let session = ClientSession(config: SessionConfig(), overlay: state.overlay)
        state.session = session
        state.wire(session)
        session.connection.sentTap = { _ in }
        session.events.connected(SessionCreated(session: UUID().uuidString))
        session.handle(Envelope(type: EventType.micState, ts: 0, data: ["state": .string("open"), "how": .string("session.create")]))
        try await stage.press(try stage.point("g100"))
        #expect(!state.live, "a group only chooses")
        try await stage.press(try stage.point(key(4)))
        #expect(stage.list.picked == [key(4)] && state.live)
        try await stage.press(try stage.point(key(4)))
        #expect(stage.list.picked.isEmpty && stage.list.inside == "g100" && !state.live)
    }

    @Test func onePressOpensTheGroupAndTheNextLetsEverybodyHear() async throws {
        let stage = try await Stage(Made.ais(7), listen: true) { twoGroups($0) }
        defer { stage.close() }
        let members = [3, 4, 5, 6]
        try await stage.press(try stage.point("g100"))
        #expect(stage.list.inside == "g100")
        #expect(stage.list.lines.rows.map(\.id) == members.map(key))
        #expect(stage.list.hearers == members.map(key))
        #expect(stage.targets == [members.map { Made.ai($0).id }])
        try await stage.press(try stage.point("g100"))
        #expect(stage.list.inside == nil && stage.list.whoHears == .everybody)
        #expect(stage.targets == [members.map { Made.ai($0).id }, []])
        #expect(stage.follows.isEmpty)
    }

    @Test func anEmptyGroupNeverMeansEverybody() async throws {
        let stage = try await Stage(Made.ais(4), listen: true) { twoGroups($0) }
        defer { stage.close() }
        // The list hides empty groups. Select Launch before its last member leaves.
        try await stage.press(try stage.point("g100"))
        #expect(stage.targets == [[Made.ai(3).id]])
        stage.state.actors = Made.ais(3)
        try await stage.wait(400)
        #expect(stage.list.whoHears == .group("g100") && stage.list.hearers.isEmpty)
        #expect(stage.list.nobodyHears?.contains("Launch") == true)
        #expect(stage.follows == [[]], "losing the group's last member ends delivery to that member")
        #expect(stage.list.told([])["nobody"] as? Bool == true, "an empty group never broadcasts")
    }

    @Test func aDepartureAndAReturnFollowTheGroupWithoutAnotherPress() async throws {
        let stage = try await Stage(Made.ais(5), listen: true) { twoGroups($0) }
        defer { stage.close() }
        try await stage.press(try stage.point("g100"))
        let pair = [Made.ai(3).id, Made.ai(4).id]
        stage.state.actors = Made.ais(4)
        try await stage.wait(400)
        #expect(stage.follows == [[pair[0]]])
        stage.state.actors = Made.ais(5)
        try await stage.wait(400)
        await stage.list.settled()
        try await stage.wait(300)
        #expect(stage.list.hearers == [key(3), key(4)])
        #expect(stage.follows == [[pair[0]], pair])
        #expect(stage.targets == [pair])
    }

    @Test(arguments: [1, 3]) func aPickedAIThatLeavesNeverMeansEverybody(_ count: Int) async throws {
        // When the last one goes the popover replaces the list with its empty state.
        let stage = try await Stage(Made.ais(count), listen: count > 1)
        defer { stage.close() }
        let picked = count - 1
        try await stage.press(try stage.point(key(picked)))
        stage.state.actors = Made.ais(picked)
        try await stage.wait(500)
        #expect(stage.list.whoHears == .ais([key(picked)]))
        #expect(stage.list.hearers.isEmpty)
        #expect(stage.list.nobodyHears?.contains(Made.ai(picked).name) == true)
        if count > 1 {
            #expect(stage.targets == [[Made.ai(picked).id]])
            #expect(stage.follows == [[]])
        } else {
            #expect(!stage.toldEverybody)
        }
    }

    @Test func returnPicksTheFirstMatchInTheList() async throws {
        var ais = (0..<7).map { Made.ai($0, room: $0 == 4 ? "studio" : "main") }
        // Only the group matches "Launch".
        ais[1].sessionTitle = "Write the spring invitation"
        for i in ais.indices { ais[i].on_call = false }
        let stage = try await Stage(ais, composer: true) { twoGroups($0, room: "all") }
        defer { stage.close() }
        stage.state.showsAllRooms = true
        try await stage.wait(400)
        await stage.list.settled()
        for (word, first) in [("Echo", 4), ("payment", 5), ("t3 code", 5), ("Studio", 4), ("Launch", 3)] {
            stage.list.letGo()
            stage.list.search = word
            try await stage.wait(400)
            let field = try #require(found(NSTextField.self, in: stage.window.contentView).first { $0.stringValue == word })
            stage.window.makeFirstResponder(field)
            let editor = try #require(field.currentEditor() as? NSTextView)
            editor.insertNewline(nil)
            try await stage.wait(400)
            #expect(stage.list.picked == [key(first)], "Return while looking for \(word)")
            #expect(stage.list.search == nil)
        }
    }

    private struct OneRow: View {
        let row: AIRoomsRow
        let list: AIList
        @Namespace private var walk

        var body: some View {
            AIRoomsRowView(row: row, list: list, hands: AIHands(), walk: walk)
                .frame(width: row.side == .line ? row.measure.right : row.measure.width)
                .environment(\.livingAvatarStatic, true)
                .environment(\.popoverShotStatic, true)
        }
    }

    // Give the view only its width. SeenRows normally gives it the height we are checking.
    private func checkHeight(_ row: AIRoomsRow, at source: SourceLocation = #_sourceLocation) {
        _ = NSApplication.shared
        let host = NSHostingView(rootView: OneRow(row: row, list: AIList()))
        let drawn = host.fittingSize.height
        #expect(abs(drawn - row.length) <= 1, "\(row.side) measured \(row.length), drew \(drawn)", sourceLocation: source)
    }

    private func ai(_ i: Int) -> AIInList {
        AIInList(key: key(i), actor: Made.ai(i), face: Made.ai(i).id)
    }

    @Test func aPlainRowTakesItsMeasuredHeight() {
        checkHeight(AIRoomsRow(thing: .ai(ai(0)), side: .whole, measure: AIRoomsMeasure(width: 448)))
    }

    @Test func twoLinesOfFacesTakeTheirMeasuredHeight() {
        let group = AIGroupHere(row: ListRow(id: "art", isGroup: true), name: "Art", things: (0..<17).map { .ai(ai($0)) })
        let row = AIRoomsRow(thing: .group(group), side: .whole, measure: AIRoomsMeasure(width: 448))
        #expect(row.faces?.crowd.height == 2 * AICrowd.line)
        checkHeight(row)
    }

    @Test func aTitleOnTwoLinesTakesItsMeasuredHeight() {
        // On a call the status takes the place of the title.
        var actor = Made.ai(1)
        actor.on_call = false
        actor.sessionTitle = "Write the invitation to the first show of the spring season"
        let boris = AIInList(key: key(1), actor: actor, face: actor.id)
        let row = AIRoomsRow(thing: .ai(boris), side: .line, measure: AIRoomsMeasure(width: 448))
        #expect(row.plate > AIRoomsMeasure.plate)
        checkHeight(row)
    }

    @Test(arguments: [false, true], [2, 3])
    func aQuestionAndItsAnswersTakeTheirMeasuredHeight(_ long: Bool, _ count: Int) {
        let title = long ? "Should we send the invitation to everyone who came to the spring show, or only to the artists who stayed for dinner?" : "Send it?"
        let answers = ["Send it", "Wait until tomorrow", "Ask me later"].prefix(count).map { CoordinatorDecisionChoice(id: $0, label: $0) }
        var ada = ai(0)
        ada.question = CoordinatorDecisionItem(id: "invite", title: title, choices: answers)
        let measure = AIRoomsMeasure(width: 448)
        checkHeight(AIRoomsRow(thing: .ai(ada), side: .whole, measure: measure))
        checkHeight(AIRoomsRow(thing: .ai(ada), side: .line, measure: measure))
        let group = AIGroupHere(row: ListRow(id: "art", isGroup: true), name: "Art", things: [.ai(ada), .ai(ai(1))])
        checkHeight(AIRoomsRow(thing: .group(group), side: .whole, measure: measure))
        // Proof adds another button even where the menu limits quick answers to two.
        if count == 3 {
            ada.question?.proofURL = URL(string: "https://example.org/invitation")
            checkHeight(AIRoomsRow(thing: .ai(ada), side: .line, measure: measure))
        }
    }

    /// New chats sorted into folders, to look at: what xDive did with its way back, the chats that wait, and inside that folder.
    @Test(.enabled(if: EveryScreenPictures.folder != nil, "Draws only when XDIVE_SHOTS names a folder")) func sortedChatsInPictures() async throws {
        for dark in [false, true] {
            let ground = dark ? "dark" : "light", stage = try await Stage(Made.ais(9), dark: dark)
            defer { stage.close() }
            var waiting = ""
            for (name, who) in [("Website", [0, 2, 5]), ("Launch", [1, 6]), ("Not sorted yet", [3, 8])] {
                let before = Set(stage.list.arrangement.rows.map(\.id))
                stage.list.group(who.map(key))
                await stage.list.settled()
                waiting = try #require(stage.list.arrangement.rows.first { $0.isGroup && !before.contains($0.id) }?.id)
                stage.list.rename(waiting, name)
                await stage.list.settled()
            }
            stage.list.heardGap(["type": "lists:gap_detected", "list": "ais-main", "open_count": 2, "unsorted_group_id": waiting, "sorting_on": true])
            stage.list.heard(["type": "lists:changed", "step": 90, "by": "xDive", "says": "xDive sorted 3 chats", "rows": [["list": "ais-main"]]])
            func look(_ name: String) async throws {
                try await stage.wait(700)
                try EveryScreenPictures().save(try #require(stage.window.contentView), "sorted-chats--\(name)--\(ground)")
            }
            try await look("done")
            stage.state.setPopoverOpen(false)
            stage.state.setPopoverOpen(true)
            await stage.list.settled()
            try await look("waiting")
            stage.list.press(group: waiting)
            try await look("inside")
        }
    }

    /// Whoever they count on stands there while the program is closed, and hears them like anybody else.
    @Test func whoeverSleepsIsThereAndHearsThem() async throws {
        var ais = Made.ais(6)
        for i in [0, 1] { (ais[i].rests, ais[i].atWork, ais[i].working_on, ais[i].on_call) = (true, false, nil, false) }
        let stage = try await Stage(ais, composer: true) { service in
            var all = AIArrangement((0..<6).map { ListRow(id: key($0), isGroup: false) })
            all.change([key(1)]) { $0.isPinned = true }
            service.lists["ais-main"] = all
        }
        defer { stage.close() }
        stage.letsYouTalk()
        try await withAScreenReader {
            try stage.picture("sleeps")
            try await stage.choose(0)
            #expect(stage.mic.isOpen && stage.targets == [[ais[0].id]] && stage.says("Ada hears you…"))
            try stage.picture("sleeps-and-hears-you")
            stage.state.session?.handle(Envelope(type: EventType.liveState, ts: 0, data: ["on": false, "reason": "quiet"]))
            try await stage.wait(400)
            #expect(stage.list.picked == [key(0)] && !stage.toldEverybody)
            try stage.picture("sleeps-and-is-picked")
        }
    }

    @Test func aClickOpensTheMicrophoneAndSaysWhoHearsYou() async throws {
        let stage = try await Stage(Made.ais(6), composer: true)
        defer { stage.close() }
        stage.letsYouTalk()
        try await withAScreenReader {
            let quiet = stage.window.frame.height
            #expect(stage.says("Message Ada…"))
            try await stage.choose(0)
            #expect(stage.mic.isOpen && stage.says("Ada hears you…") && !stage.says("Message Ada…"))
            try stage.picture("talk-hears-you")
            try await stage.takes("turn_talk")
            #expect(stage.mic.isOpen && stage.targets == [[Made.ai(0).id]], "whoever takes turns stays chosen")
            #expect(stage.says("Ada hears you…") && stage.says("Stop listening") && !stage.says("Dictate message"))
            #expect(stage.window.frame.height == quiet, "nothing jumps")

            let before = try stage.endOfLine()
            let long = "Can you look at the login page and then at everything else that is slow on a Tuesday, and tell me what you would do about it first"
            try await stage.hears(long)
            #expect(stage.state.liveVoicePartialText == long)
            let during = try stage.endOfLine()
            #expect(zip(before, during).filter { abs($0 - $1) > 0.1 }.count > 50, "the words reach the end of the field")
            #expect(!stage.says(long) && stage.box?.stringValue == "", "unfinished speech is private and never in the draft")
            #expect(stage.window.frame.height == quiet, "however long it is")
            try stage.picture("talk-while-speaking")
            stage.state.session?.handle(Envelope(type: EventType.labelUpdated, ts: 0, data: ["label": "Listening"]))
            try await stage.wait(100)
            #expect(stage.state.liveVoicePartialText.isEmpty && stage.says("Ada hears you…"), "an um came to nothing, and its words are gone")
            stage.state.handleCoordinatorActivityEvent(type: "room:message_delivered", payload: [
                "text": "Can you help?", "modality": "voice", "targets": [Made.ai(0).id], "target_count": 1, "delivered": true,
            ])
            try await stage.wait(100)
            #expect(stage.says("Ada got it: Can you help?"))
            try stage.picture("talk-got-it")

            try await stage.choose(1, waitingFor: "Boris hears you…")
            #expect(stage.list.picked == [key(1)])
            #expect(stage.targets.last == [Made.ai(1).id])
            #expect(stage.state.whoGotIt == nil)
            #expect(stage.state.liveVoicePartialText.isEmpty)
            #expect(stage.mic.isOpen && stage.says("Boris hears you…"), "and what somebody else got is no news here")
            stage.state.setMicMuted(true)
            try await stage.wait(100)
            #expect(stage.says("Nobody hears you while the microphone is muted."))
            stage.state.setMicMuted(false)
            stage.state.session?.handle(Envelope(type: EventType.liveState, ts: 0, data: ["on": false, "reason": "quiet"]))
            try await stage.wait(300)
            #expect(!stage.mic.isOpen && stage.says("Message Boris…") && stage.says("Dictate message"))
        }
    }

    /// On a new Mac what hears them is still on its way.
    @Test func itSaysHowFarItIsUntilSomebodyCanHearYou() async throws {
        let stage = try await Stage(Made.ais(6), composer: true), folder = FileManager.default.temporaryDirectory.appendingPathComponent("ears-\(UUID().uuidString)")
        defer { stage.close(); try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let ears = folder.appendingPathComponent("ears"), comes = "Getting ready to hear you: 175 of 700 MB. Or type…"
        try """
        case "$0" in
          status) [ -f "\(ears.path)" ] && E=0 || E=700000000; echo "parakeet:v3:speech to text $E";;
          install) echo "progress 0.25"; while [ ! -f "\(ears.path)" ]; do sleep 0.1; done; echo ready;;
        esac
        """.write(to: folder.appendingPathComponent("tool"), atomically: true, encoding: .utf8)
        stage.state.speech.tool = { ("/bin/sh", ["-c", ". \"$1\"", $0[1], folder.appendingPathComponent("tool").path]) }
        stage.state.speech.internet = { tell in DispatchQueue.main.async { tell(.there) }; return NSObject() }
        stage.state.speech.mayFetch = true
        stage.letsYouTalk()
        try await withAScreenReader {
            let quiet = stage.window.frame.height
            try await stage.choose(0)
            for _ in 0..<100 where !stage.says(comes) { try await stage.wait(50) }
            #expect(stage.mic.isOpen && stage.says(comes) && !stage.says("Ada hears you…") && stage.window.frame.height == quiet)
            try stage.picture("talk-fetches")
            try "".write(to: ears, atomically: true, encoding: .utf8)
            for _ in 0..<100 where !stage.says("Ada hears you…") { try await stage.wait(50) }
            #expect(stage.mic.isOpen && stage.says("Ada hears you…"))
        }
    }

    @Test func theOneYouChoseStaysChosenInTheOtherMode() async throws {
        for streams in [false, true] {
            var ais = Made.ais(6)
            ais[0].hasStreamSlot = streams
            let stage = try await Stage(ais, composer: true)
            defer { stage.close() }
            stage.letsYouTalk()
            try await stage.choose(0)
            #expect(stage.mic.isOpen && stage.targets == [[Made.ai(0).id]])
            try await stage.takes("live_duplex")
            // Also when it can't hear this: with nobody chosen, what was said to it would go to everybody.
            #expect(stage.mic.isOpen && stage.targets.last == [Made.ai(0).id])
            stage.state.setLive(false)
            try await stage.wait(300)
            #expect(stage.targets.last == [Made.ai(0).id])
        }
    }

    @Test func itSaysHowManyHearYou() {
        #expect(PopoverView.whoHears([]) == "Say a name, or click somebody…")
        #expect(PopoverView.whoHears(["Ada"]) == "Ada hears you…")
        #expect(PopoverView.whoHears(["Ada", "Boris"]) == "Ada and Boris hear you…")
        #expect(PopoverView.whoHears(["Ada", "Boris", "Cleo"]) == "3 AIs hear you…")
    }

    @Test func theFirstLetterClosesTheMicrophoneUnlessYouSpoke() async throws {
        for hasSpoken in [false, true] {
            let stage = try await Stage(Made.ais(6), composer: true)
            defer { stage.close() }
            stage.letsYouTalk()
            try await stage.choose(0)
            try #require(stage.mic.isOpen)
            if hasSpoken { try await stage.hears("Can you") }
            try await stage.type("H")
            #expect(stage.box?.stringValue == "H" && stage.mic.isOpen == hasSpoken)
            // What is written already was meant for somebody. A click says for whom.
            if !hasSpoken {
                try await stage.choose(0)
                try await stage.choose(1)
                #expect(stage.targets.last == [Made.ai(1).id] && !stage.mic.isOpen)
            }
        }
    }

    /// It may choose whom you talk to. Whether you're heard is yours.
    @Test func anAIsPressNeverTouchesTheMicrophone() async throws {
        let stage = try await Stage(Made.ais(6), composer: true)
        defer { stage.close() }
        stage.letsYouTalk()
        for isOpen in [false, true] {
            if isOpen {
                stage.state.isReplayedInput = { false }
                try await stage.choose(0)
                try #require(stage.mic.isOpen)
            }
            stage.state.isReplayedInput = { true }
            try await stage.choose(0)
            #expect(stage.mic.isOpen == isOpen)
            try await stage.choose(0)
            #expect(stage.mic.isOpen == isOpen)
        }
        #expect(stage.targets.count == 5, "each press chose, or took the choice back")
        try await withAScreenReader {
            func presses(_ button: String) async throws {
                try await XdiveAppTests.press(button, in: stage.window.contentView)
                try await stage.wait(300)
            }
            try await presses("Stop listening")
            try await presses(PopoverView.micMuteTooltip(isMicMuted: false))
            #expect(stage.mic.isOpen && stage.state.live && !stage.state.isMicMuted)
            stage.state.setLive(false)
            try await stage.wait(300)
            try await presses("Live")
            try await presses("Dictate message")
            #expect(!stage.mic.isOpen && stage.state.voiceCaptureMode == .idle)
        }
    }

    @Test func oneButtonTurnsAMutedMicrophoneOnAgain() async throws {
        let stage = try await Stage(Made.ais(6), composer: true)
        defer { stage.close() }
        stage.letsYouTalk()
        stage.state.setMicMuted(true)
        try await withAScreenReader {
            try await stage.choose(0)
            #expect(!stage.mic.isOpen && stage.state.isMicMuted)
            #expect(stage.says("You turned the microphone off, so nobody hears you.") && stage.says("Message Ada…"))
            try stage.picture("talk-turned-off")
            try XdiveAppTests.press("Turn it on", in: stage.window.contentView)
            try await stage.wait(300)
            #expect(stage.mic.isOpen && !stage.state.isMicMuted && stage.says("Ada hears you…") && !stage.says("Turn it on"))
        }
    }

    /// A gesture or an AI can close it too, and the button beside Live shows that and opens it with one press.
    @Test func theButtonBesideLiveOpensWhatAGestureClosed() async throws {
        let stage = try await Stage(Made.ais(6), composer: true)
        defer { stage.close() }
        stage.letsYouTalk()
        try await stage.choose(0)
        let session = try #require(stage.state.session)
        try await withAScreenReader {
            session.setMicPaused(true)
            try await stage.wait(300)
            #expect(session.micPaused && !stage.state.isMicMuted && stage.state.isMicOff)
            try XdiveAppTests.press(PopoverView.micMuteTooltip(isMicMuted: true), in: stage.window.contentView)
            try await stage.wait(300)
            #expect(!session.micPaused && !stage.state.isMicOff)
        }
    }

    @Test func aSecondClickOnTheSameOneClosesIt() async throws {
        let stage = try await Stage(Made.ais(6), composer: true)
        defer { stage.close() }
        stage.letsYouTalk()
        for isOpen in [true, false] {
            try await stage.choose(0)
            #expect(stage.mic.isOpen == isOpen)
        }
        #expect(stage.targets == [[Made.ai(0).id], []])
    }

    /// A window grows at once and gets smaller when what is in it has arrived. Pulled at its edge, it comes along at once.
    @Test func aWindowFollowsWhatIsInIt() async throws {
        try await Theme.Motion.$reduceInTest.withValue(false) {
            let window = UnseenWindow(contentRect: CGRect(x: -30000, y: -30000, width: 300, height: 100), styleMask: .borderless, backing: .buffered, defer: true)
            window.isReleasedWhenClosed = false
            let follow = WindowFit(window), small = window.frame, tall = CGRect(x: small.minX, y: small.maxY - 400, width: 300, height: 400)
            follow.fit(tall)
            #expect(window.frame == tall)
            follow.fit(small)
            #expect(window.frame == tall, "still drawn large")
            try await Task.sleep(for: .milliseconds(700))
            #expect(window.frame == small)
            follow.fit(tall)
            follow.fit(small, atOnce: true)
            #expect(window.frame == small)
            follow.fit(tall)
            follow.fit(small)
            follow.fit(tall)
            try await Task.sleep(for: .milliseconds(700))
            #expect(window.frame == tall, "it grew again on the way")
            follow.fit(small)
            let moved = tall.offsetBy(dx: 45, dy: 0)
            window.setFrame(moved, display: true)
            try await Task.sleep(for: .milliseconds(700))
            #expect(window.frame == moved, "a drag takes precedence")
        }
        await Theme.Motion.$reduceInTest.withValue(true) {
            let window = UnseenWindow(contentRect: CGRect(x: -30000, y: -30000, width: 300, height: 400), styleMask: .borderless, backing: .buffered, defer: true)
            window.isReleasedWhenClosed = false
            let small = CGRect(x: -30000, y: -29700, width: 300, height: 100)
            WindowFit(window).fit(small)
            #expect(window.frame == small, "with Reduce Motion nothing is on its way")
        }
    }

    /// During a size change the menu and its window may disagree for one frame. The first row stays put.
    @Test func theMenuStaysAtTheTopEvenWhileItsWindowIsTooSmall() async throws {
        let stage = try await Stage(Made.ais(12, onCall: false), composer: true)
        defer { stage.close() }
        let menu = PopoverView(state: stage.state, maximumHeight: 937, initialComposerOpen: true)
        let probe = DrawProbe()
        let host = NSHostingController(rootView: PopoverPanelHostView(
            anchor: PopoverAnchorState(), buildContent: { _, _, _, _, _ in menu }, onSizeChange: { _ in }
        ).environment(\.drawProbe, probe).environment(\.livingAvatarStatic, true))
        host.sizingOptions = []
        let window = UnseenWindow(contentViewController: host)
        defer { window.contentViewController = nil }
        window.styleMask = [.borderless]
        func firstRow(_ height: CGFloat) async throws -> CGFloat {
            window.setFrame(CGRect(x: -30000, y: -30000 - height, width: PopoverView.fixedWidth, height: height), display: true)
            window.layoutIfNeeded()
            try await Task.sleep(for: .milliseconds(300))
            window.layoutIfNeeded()
            CATransaction.flush()
            return try #require(probe.places[Made.ai(0).id]?()).minY
        }
        window.setContentSize(CGSize(width: PopoverView.fixedWidth, height: 700))
        try await withAScreenReader {
            try await settle(window)
            try stage.openPeople(in: window)
            try await settle(window)
        }
        let tall = try await firstRow(700)
        let short = try await firstRow(400)
        let back = try await firstRow(700)
        #expect(abs(tall - short) <= 1 && abs(tall - back) <= 1)
    }

    /// The list scrolls and nothing around it does, so the search above it and a notice below it can always be seen.
    @Test func theListGivesWayToANotice() async throws {
        let stage = try await Stage(Made.ais(42, onCall: false), composer: true)
        defer { stage.close() }
        try await withAScreenReader {
            try stage.openPeople()
        }
        func scrolling() -> [NSScrollView] {
            found(NSScrollView.self, in: stage.window.contentView).filter { ($0.documentView?.frame.height ?? 0) > $0.contentView.bounds.height + 1 }
        }
        try await stage.wait(600)
        let alone = try #require(scrolling().first?.frame.height)
        #expect(scrolling().count == 1 && alone <= AIRoomsMeasure.most + 1, "\(scrolling().map(\.frame))")
        stage.state.shortcutNote = "Another app has the shortcut ⌥Space. Choose a different one in Settings, under Shortcuts."
        try await stage.wait(600)
        let beside = try #require(scrolling().first?.frame.height)
        #expect(scrolling().count == 1 && beside < alone && beside > AIRoomsMeasure.least, "\(scrolling().map(\.frame))")
        #expect(stage.window.frame.height <= PopoverView.maxListHeight)
        try stage.picture("menu-list-with-a-notice")
        stage.state.shortcutNote = nil
        try await stage.wait(600)
        let restored = try #require(scrolling().first?.frame.height)
        #expect(abs(restored - alone) <= 1)
    }

    @Test func aFaceCanLeaveItsRowForAnotherGroup() async throws {
        let stage = try await Stage(Made.ais(10)) { twoGroups($0) }
        defer { stage.close() }
        let from = try stage.face(4)
        var to = try stage.point("g101")
        try stage.mouse(.leftMouseDown, from)
        to = try await stage.drag(from: from, to: to)
        let held = try #require(stage.list.names.now)
        #expect(held.isGuest && held.id == key(4) && held.lit == "g101")
        try await stage.letGo(to)
        #expect(stage.list.arrangement.siblings(of: "g100") == [key(3), key(5), key(6)])
        #expect(stage.list.arrangement.siblings(of: "g101") == [key(8), key(9), key(4)])
        #expect(stage.targets.isEmpty)
    }

    @Test func aTileDroppedBetweenTwoStaysThere() async throws {
        let stage = try await Stage(Made.ais(8))
        defer { stage.close() }
        let from = try await stage.take(key(0))
        var to = try stage.point(key(2), 0.9)
        to = try await stage.drag(from: from, to: to)
        #expect(stage.list.names.isDragging)
        try await stage.letGo(to)
        #expect(stage.list.names.now == nil)
        #expect(order(stage).prefix(4) == [key(1), key(2), key(0), key(3)])
        #expect(stage.targets.isEmpty, "letting go is no click")
        #expect(stage.service.lists["ais-main"]?.rows.prefix(4).map(\.id) == [key(1), key(2), key(0), key(3)], "the service has it, too")
    }

    @Test func escapePutsItBack() async throws {
        let stage = try await Stage(Made.ais(8))
        defer { stage.close() }
        let before = order(stage)
        let from = try await stage.take(key(0))
        try await stage.drag(from: from, to: try stage.point(key(2), 0.9))
        #expect(stage.list.stepBack(), "Escape is for the drag, not for the menu")
        try await stage.letGo(from)
        #expect(order(stage) == before && stage.list.names.now == nil)
        #expect(!stage.service.asked.contains { $0["op"] as? String == "lists_move" })
    }

    @Test func heldOverAnotherTheTwoAreAGroup() async throws {
        let stage = try await Stage(Made.ais(8))
        defer { stage.close() }
        let from = try await stage.take(key(0))
        var to = try stage.point(key(1))
        to = try await stage.drag(from: from, to: to)
        // A busy Mac takes longer for the way than the pointer has to rest.
        if isAlone { #expect(stage.list.names.now?.lit == nil, "only passing lights nothing") }
        try await stage.wait(700)
        #expect(stage.list.names.now?.lit == key(1))
        try await stage.letGo(to)
        let group = try #require(firstGroup(stage.list))
        #expect(stage.list.arrangement.inside(group.id).map(\.id) == [key(1), key(0)])
        #expect(group.name == "Boris & Ada" && group.colour != nil && stage.list.naming == group.id)
        let editor = found(NSTextView.self, in: stage.window.contentView).first { $0.isFieldEditor }
        #expect(editor?.string == "Boris & Ada")
        #expect(editor?.selectedRange() == NSRange(location: 0, length: 11), "ready to be typed over")
        try stage.picture("list-named-light")
    }

    @Test func intoAGroupAndOutOfIt() async throws {
        let stage = try await Stage(Made.ais(8)) { service in
            var all = AIArrangement((0..<8).map { ListRow(id: key($0), isGroup: false) })
            all.group([key(1), key(2)], as: ListRow(id: "g100", isGroup: true, name: "Launch", colour: "#7C4DFF"))
            service.lists["ais-main"] = all
        }
        defer { stage.close() }
        var to = try await stage.carry(key(0), to: "g100")
        try await stage.wait(300)
        try await stage.letGo(to)
        #expect(stage.list.arrangement.inside("g100").map(\.id) == [key(1), key(2), key(0)])

        try await stage.press(try stage.point("g100"))
        try #require(stage.list.inside == "g100")
        to = try await stage.carry(key(2), to: key(3))
        #expect(stage.list.lines.now?.lit == key(3))
        try await stage.letGo(to)
        #expect(stage.list.arrangement.siblings(of: "g100") == [key(1), key(0)])
        let new = try #require(stage.list.naming)
        #expect(stage.list.arrangement.siblings(of: new) == [key(3), key(2)])
        #expect(stage.list.arrangement.row(new)?.parent == nil)
    }

    @Test func aLineCanGoIntoAGroupInsideTheOpenGroup() async throws {
        let stage = try await Stage(Made.ais(5)) { service in
            var all = AIArrangement((0..<5).map { ListRow(id: key($0), isGroup: false) })
            all.group([key(2)], as: ListRow(id: "g101", isGroup: true, name: "Art"))
            all.group([key(0), key(1), "g101"], as: ListRow(id: "g100", isGroup: true, name: "Launch"))
            service.lists["ais-main"] = all
        }
        defer { stage.close() }
        try await stage.press(try stage.point("g100"))
        try #require(stage.list.inside == "g100")
        let to = try await stage.carry(key(0), to: "g101")
        try await stage.wait(700)
        #expect(stage.list.lines.now?.lit == "g101")
        try await stage.letGo(to)
        #expect(stage.list.arrangement.inside("g101").map(\.id) == [key(2), key(0)])
        #expect(stage.list.arrangement.above(key(0)) == ["g101", "g100"])
        // Press the sign. A short name ends just before the first face.
        try await stage.press(try stage.point("g101", across: AIRoomsMeasure.post / 2))
        #expect(stage.list.inside == "g101")
        #expect(stage.list.hearers == [key(2), key(0)])
    }

    @Test(arguments: [false, true]) func theAppsOwnEventsReachTheDrag(_ inside: Bool) async throws {
        let stage = try await Stage(Made.ais(7)) { twoGroups($0) }
        defer { stage.close() }
        if inside { try await stage.press(try stage.point("g100")) }
        let id = inside ? key(3) : key(0)
        let from = try stage.face(inside ? 3 : 0)
        for (type, y) in [(NSEvent.EventType.leftMouseDown, CGFloat(0)), (.leftMouseDragged, 3), (.leftMouseDragged, 30)] {
            let event = try #require(NSEvent.mouseEvent(
                with: type, location: CGPoint(x: from.x, y: from.y - y), modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: stage.window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1
            ))
            NSApp.sendEvent(event)
        }
        let held = [stage.list.names, stage.list.lines].compactMap { $0.now?.id }
        #expect(held == [id])
        stage.list.names.cancel()
        stage.list.lines.cancel()
    }

    @Test func aRoomsNameGoesThere() async throws {
        let stage = try await Stage([Made.ai(0), Made.ai(1), Made.ai(2, room: "studio")])
        defer { stage.close() }
        stage.state.showsAllRooms = true
        try await stage.wait(300)
        await stage.list.settled()
        try await stage.wait(300)
        #expect(stage.list.place == .allRooms && order(stage).count == 3)
        #expect(stage.service.asked.last?["all"] as? Bool == true)
        let sight = try #require(stage.sight)
        try await stage.press(try stage.point(key(2), across: sight.bounds.width - 45))
        #expect(!stage.state.showsAllRooms && stage.state.activeRoomID == "studio")
        #expect(stage.list.place == .room("studio"))
    }

    /// 100 AIs in 8 groups, one of them dragged back and forth.
    @Test func aDragKeepsUp() async throws {
        let stage = try await Stage(Made.ais(100), still: false) { service in
            var all = AIArrangement((0..<100).map { ListRow(id: key($0), isGroup: false) })
            for group in 0..<8 {
                all.group((0..<6).map { key(group * 12 + $0) }, as: ListRow(id: "g10\(group)", isGroup: true, name: "Group \(group)", colour: "#7C4DFF"))
            }
            service.lists["ais-main"] = all
        }
        defer { stage.close() }
        try await stage.wait(900)
        let still = try await turns(120) {}
        let from = try await stage.take("g100")
        let clip = try #require(stage.sight?.enclosingScrollView)
        let seen = clip.convert(clip.bounds, to: nil)
        let (low, high) = (seen.minY + 10, seen.maxY - 10)
        var gaps = Set<Int>(), inTheAir = 0, atTheEnd = 0, at = from, way: CGFloat = 1
        let built = stage.probe.built.count
        func move() throws {
            var along = at.y + way * 9
            if along > high || along < low {
                // A while at each end, where the list goes along.
                along = min(high, max(low, along))
                atTheEnd += 1
                if atTheEnd == 40 { (atTheEnd, way) = (0, -way) }
            }
            at.y = along
            try stage.mouse(.leftMouseDragged, at)
            if let gap = stage.list.names.now?.gap { gaps.insert(gap) }
            inTheAir += stage.list.names.isDragging ? 1 : 0
        }
        let dragged = try await turns(300, move)
        var loads = [0.0, 0.0, 0.0]
        getloadavg(&loads, 3)
        let place = "list"
        for (what, now) in [("nothing dragged", still), ("a drag", dragged)] {
            let all = now.all
            print(String(format: "MEASURED drag in the %@, 100 AIs in 8 groups, load %.0f, %@: the main thread works %.0f ms each second, in turns of p50 %.1f, p99 %.1f, at most %.1f ms; %d of %d turns over 16.7 ms",
                         place, loads[0], what, now.perSecond, all[all.count / 2], all[all.count * 99 / 100], all[all.count - 1], all.filter { $0 > 16.7 }.count, all.count))
        }
        print("MEASURED drag in the \(place): \(gaps.count) places passed, \(stage.probe.built.count - built) tiles built")
        #expect(inTheAir == 300, "it fell")
        #expect(gaps.count > 4, "the others made no room")
        if isAlone { #expect(dragged.all.filter { $0 > 16.7 }.count <= 3, "more than one picture in a hundred is missing") }
        // Where the time goes, looked at apart from the measuring.
        if let pictures {
            let look = Process()
            look.executableURL = URL(fileURLWithPath: "/usr/bin/sample")
            look.arguments = ["\(ProcessInfo.processInfo.processIdentifier)", "4", "2", "-mayDie", "-file", "\(pictures)/sample-drag-list.txt"]
            look.standardOutput = FileHandle.nullDevice
            look.standardError = FileHandle.nullDevice
            try look.run()
            _ = try await turns(160, move)
        }
        try await stage.letGo(at)
    }

    /// The main thread's turns while `does` is done over and over, the shortest first, and its work in each second.
    private func turns(_ count: Int, _ does: () throws -> Void) async throws -> (all: [Double], perSecond: Double) {
        let turns = Turns()
        let began = threadMs(), clock = CACurrentMediaTime()
        turns.start()
        for _ in 0..<count {
            try does()
            try await Task.sleep(for: .milliseconds(16))
        }
        return (turns.stop(), (threadMs() - began) / (CACurrentMediaTime() - clock))
    }

    // MARK: Pictures

    @Test(arguments: [false, true]) func picturesOfGroups(_ dark: Bool) async throws {
        guard pictures != nil else { return }
        let side = dark ? "dark" : "light"
        let stage = try await Stage(Made.ais(14), dark: dark) { twoGroups($0) }
        defer { stage.close() }
        try stage.picture("list-groups-\(side)")
        stage.list.press(group: "g100")
        await stage.list.settled()
        try await stage.wait(700)
        try stage.picture("list-open-\(side)")
        stage.list.press(group: "g100")
        await stage.list.settled()
        try await stage.wait(700)
        let from = try await stage.carry(key(0), to: "g101", 0.1)
        try await stage.drag(from: from, to: CGPoint(x: from.x, y: from.y + 5), steps: 4)
        try await stage.wait(500)
        try stage.picture("list-drag-\(side)")
        stage.list.names.cancel()
        try await stage.letGo(from)
        let over = try await stage.carry(key(2), to: key(0))
        try await stage.wait(900)
        try stage.picture("list-held-over-\(side)")
        #expect(stage.list.names.now?.lit == key(0))
        stage.list.names.cancel()
        try await stage.letGo(over)

        stage.service.change("group", ["room": "main", "rows": [key(0), key(2)], "name": "Today", "colour": "#F97316"], by: "Axel", says: "Axel put 2 AIs into “Today”")
        await stage.list.settled()
        try await stage.wait(700)
        try stage.picture("undo-\(side)")
    }

    @Test(arguments: [false, true]) func aGroupDroppedIntoAnotherSaysSoAndGoesBack(_ dark: Bool) async throws {
        let side = dark ? "dark" : "light"
        let stage = try await Stage(Made.ais(14), dark: dark) { twoGroups($0) }
        defer { stage.close() }
        let before = order(stage)
        let to = try await stage.carry("g100", to: "g101")
        try await stage.wait(900)
        let one = stage.list.name(of: try #require(stage.list.arrangement.row("g101")))
        #expect(stage.list.landing == "Into “\(one)”, still a group of its own")
        try stage.picture("list-into-a-group-\(side)")
        try await stage.letGo(to)
        #expect(stage.list.landing == nil && stage.list.arrangement.row("g100")?.parent == "g101")
        let after = order(stage)
        #expect(stage.list.lastStep != nil)
        try await stage.wait(700)
        try stage.picture("list-went-in-\(side)")
        #expect(stage.list.takeBack())
        await stage.list.settled()
        #expect(order(stage) == before && stage.list.lastStep == nil)
        #expect(stage.list.takeBack(again: true))
        await stage.list.settled()
        #expect(order(stage) == after)
    }

    @Test(arguments: [false, true]) func underALongListTheLineIsStillThere(_ dark: Bool) async throws {
        let side = dark ? "dark" : "light"
        let stage = try await Stage(Made.ais(40), dark: dark) { twoGroups($0) }
        defer { stage.close() }
        let height = stage.window.frame.height
        let to = try await stage.carry("g100", to: "g101")
        try await stage.wait(900)
        try stage.picture("long-into-a-group-\(side)")
        #expect(stage.list.landing != nil && stage.window.frame.height == height, "the list gives way, the menu stays as tall")
        try await stage.letGo(to)
        try await stage.wait(700)
        try stage.picture("long-went-in-\(side)")
        #expect(stage.list.lastStep != nil && stage.window.frame.height <= height)
    }

    @Test func commandZIsForWhatIsNewest() throws {
        let panel = PopoverPanel(contentRect: CGRect(x: 0, y: 0, width: 200, height: 80), styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isReleasedWhenClosed = false
        defer { panel.close() }
        let text = NSTextView(frame: CGRect(x: 0, y: 0, width: 200, height: 80))
        text.allowsUndo = true
        panel.contentView = text
        panel.makeFirstResponder(text)
        var heard: [Bool] = []
        panel.onTakeBack = { heard.append($0); return true }
        func press(_ keys: NSEvent.ModifierFlags) throws -> Bool {
            let letter = keys.contains(.shift) ? "Z" : "z"
            return panel.performKeyEquivalent(with: try #require(NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: keys, timestamp: 0, windowNumber: panel.windowNumber, context: nil,
                characters: letter, charactersIgnoringModifiers: letter, isARepeat: false, keyCode: 6
            )))
        }
        #expect(try press(.command) && press([.command, .shift]) && heard == [false, true])
        // Typed since: that is the field's own.
        text.insertText("hello", replacementRange: NSRange(location: 0, length: 0))
        #expect(text.undoManager?.canUndo == true)
        _ = try press(.command)
        #expect(heard.count == 2)
        // The list changed after that.
        panel.forgetsWhatWasTyped()
        #expect(try press([.command, .capsLock]) && heard == [false, true, false] && text.string == "hello")
        text.insertText("!", replacementRange: NSRange(location: 5, length: 0))
        _ = try press(.command)
        #expect(heard.count == 3, "what is typed next is the newest again")
        #expect(try !press([.command, .option]) && heard.count == 3)
    }

    @Test(arguments: [false, true]) func picturesOfNestedGroups(_ dark: Bool) async throws {
        guard pictures != nil else { return }
        let side = dark ? "dark" : "light"
        let stage = try await Stage(Made.ais(9), dark: dark) { service in
            var all = AIArrangement((0..<9).map { ListRow(id: key($0), isGroup: false) })
            all.group([key(4), key(5)], as: ListRow(id: "g101", isGroup: true, name: "Art", colour: "#EC4899", icon: "paintbrush.fill"))
            all.group([key(3), "g101"], as: ListRow(id: "g100", isGroup: true, name: "Launch", colour: "#7C4DFF", icon: "sparkles"))
            all.change([key(1)]) { $0.isPinned = true }
            service.lists["ais-main"] = all
        }
        defer { stage.close() }
        try await stage.wait(700)
        try stage.picture("list-\(side)")
        stage.list.press(ai: key(0))
        stage.list.press(ai: key(2), adding: true)
        stage.list.press(ai: key(3), adding: true)
        try await stage.wait(500)
        try stage.picture("list-chosen-\(side)")
        stage.list.letGo()
        stage.list.press(group: "g100")
        try await stage.wait(500)
        try stage.picture("list-nested-\(side)")
        let to = try await stage.carry(key(3), to: "g101")
        try await stage.wait(600)
        try stage.picture("list-nested-drag-\(side)")
        #expect(stage.list.lines.now?.lit == "g101")
        stage.list.lines.cancel()
        try await stage.letGo(to)
        stage.list.fitting = .look("g100")
        try await stage.wait(500)
        try stage.picture("group-look-\(side)")
        stage.list.fitting = .character([key(0), key(1), key(2)])
        try await stage.wait(900)
        try stage.picture("character-\(side)")
    }

    @Test(arguments: [false, true]) func picturesOfHelpers(_ dark: Bool) async throws {
        guard pictures != nil else { return }
        let side = dark ? "dark" : "light"
        var ais = Made.ais(10)
        ais[1].canonicalKey = "t3:boris"
        for index in 3..<9 { ais[index].parent = "t3:boris" }
        let stage = try await Stage(ais, dark: dark)
        defer { stage.close() }
        try stage.picture("helpers-\(side)")
        try await stage.press(try stage.face(1))
        #expect(stage.list.picked == ["ai:t3:boris"])
        try stage.picture("helpers-picked-\(side)")
    }

    @Test(arguments: [false, true]) func picturesOfAllRooms(_ dark: Bool) async throws {
        guard pictures != nil else { return }
        let side = dark ? "dark" : "light"
        let ais = (0..<9).map { Made.ai($0, room: [1, 4, 5, 8].contains($0) ? "studio" : "main") }
        let stage = try await Stage(ais, dark: dark) { twoGroups($0, room: "all") }
        defer { stage.close() }
        stage.state.showsAllRooms = true
        try await stage.wait(500)
        await stage.list.settled()
        try await stage.wait(500)
        try stage.picture("rooms-\(side)")
        stage.list.press(group: "g100")
        try await stage.wait(600)
        try stage.picture("rooms-list-\(side)")
    }

    @Test(arguments: [false, true]) func picturesOfFewAndMany(_ dark: Bool) async throws {
        guard pictures != nil else { return }
        let side = dark ? "dark" : "light"
        for (name, ais) in [("one", Made.ais(1)), ("forty", Made.ais(40))] {
            let stage = try await Stage(ais, dark: dark)
            try stage.picture("\(name)-list-\(side)")
            stage.close()
        }
        var long = Made.ais(4)
        long[0].name = "Wolfeschlegelsteinhausenbergerdorff"
        let stage = try await Stage(long, dark: dark) { service in
            var all = AIArrangement((0..<4).map { ListRow(id: key($0), isGroup: false) })
            all.group([key(1), key(2)], as: ListRow(id: "g100", isGroup: true, name: "Everything we still want to do before the spring release", colour: "#2563EB", icon: "leaf.fill", isPinned: true))
            service.lists["ais-main"] = all
        }
        try stage.picture("long-list-\(side)")
        stage.list.press(group: "g100")
        try await stage.wait(600)
        try stage.picture("long-open-\(side)")
        stage.close()
    }
}
}
