import AppKit
import QuartzCore
import ScreenLookMacChrome
import SwiftUI
import Testing
@testable import XdiveApp
@testable import XdiveClient
import XdiveCore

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

    static func ais(_ count: Int) -> [ActorSeen] { (0..<count).map { ai($0) } }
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
    /// Whom a click chose to talk to, each time.
    var targets: [[String]] { chosen.targets }
    private final class Chosen { var targets: [[String]] = [] }
    private let chosen = Chosen()
    var list: AIList { state.aiList }

    init(_ ais: [ActorSeen], still: Bool = true, dark: Bool = false, width: CGFloat? = nil, arrange: (ListService) -> Void = { _ in }) async throws {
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
            if request["op"] as? String == "set_targeted_actors" { chosen.targets.append(request["targeted_actor_ids"] as? [String] ?? []) }
            guard (request["op"] as? String)?.hasPrefix("lists_") == true else { throw URLError(.cannotConnectToHost) }
            return try await service.send(request)
        }
        state.rooms = [RoomSummary(id: "main", name: "Main", peerCount: ais.count), RoomSummary(id: "studio", name: "Studio", peerCount: 2)]
        state.actors = ais
        self.state = state
        service.hears.append(state.aiList)
        let view = PopoverView(state: state, maximumHeight: 937, preferredWidth: width)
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
            for drag in [state.aiList.inStrip, state.aiList.inList] { drag.look = { look } }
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
        state.setPopoverOpen(false)
        window.orderOut(nil)
        window.contentViewController = nil
        UserDefaults().removePersistentDomain(forName: suite)
    }

    /// The part that turns presses into drags. It is as long as the list.
    var sight: ReorderListener? {
        if let known, known.window != nil, known.axis == (list.isWhole ? .vertical : .horizontal) { return known }
        known = found(ReorderListener.self, in: window.contentView).first
        return known
    }
    private weak var known: ReorderListener?

    func scroll(to start: CGFloat) {
        guard let clip = sight?.enclosingScrollView?.contentView else { return }
        let whole = clip.documentView?.frame.size ?? .zero
        let start = min(start, max(0, list.isWhole ? whole.height - clip.bounds.height : whole.width - clip.bounds.width))
        clip.scroll(to: list.isWhole ? CGPoint(x: 0, y: start) : CGPoint(x: start, y: 0))
        draw()
    }

    /// The middle of a tile, or `share` of the way through it, as the window counts.
    func point(_ id: String, _ share: CGFloat = 0.5) throws -> CGPoint {
        let sight = try #require(sight)
        let now = list.drag.now
        let spots = ReorderSpots(
            rows: ReorderDrag.rest(of: list.drag.rows, without: now?.ids ?? []), held: now?.length ?? 0,
            spacing: list.isWhole ? AIWholeList.gap : ScreenLookControlMetrics.gap, beside: 0.3
        )
        let index = try #require(spots.rows.firstIndex { $0.id == id })
        let along = spots.starts(gap: now?.gap ?? -1)[index] + spots.rows[index].length * share
        return sight.convert(list.isWhole ? CGPoint(x: 90, y: along) : CGPoint(x: along, y: sight.bounds.height / 2), to: nil)
    }

    func mouse(_ type: NSEvent.EventType, _ point: CGPoint) throws {
        let event = try #require(NSEvent.mouseEvent(
            with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
            context: nil, eventNumber: 0, clickCount: 1, pressure: type == .leftMouseUp ? 0 : 1
        ))
        // As the app does it: the drag hears it first, the window gets what is left.
        guard let left = sight.map({ $0.hear(event) }) ?? event, let view = window.contentView else { return }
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
        state.provider = "OpenAI"
        state.model = "gpt-6-luna"
        state.consent = Disclosure.Consent(accepted: Set(state.recipients(includeLive: true)))
        state.startAudioWatch = { _ in {} }
        state.readPermissions = { .init(screenRecording: true, accessibility: true, microphone: .allowed) }
        state.recordReadiness = { _ in }
        state.overlay.opensWindows = false
        state.pressedByAnAI = { false }  // other tests run beside this one, and there an AI may be pressing
        state.session = ClientSession(config: SessionConfig(), overlay: state.overlay)
        state.wire(state.session!)
    }

    /// Presses an AI in the list the way a screen reader does, so no window has to be there for it.
    func choose(_ i: Int) async throws {
        try await withAScreenReader {
            try await wait(100)
            try XdiveAppTests.press(Made.ai(i).name, in: window.contentView)
            try await wait(400)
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

    /// Along a straight line, as a hand would.
    func drag(from: CGPoint, to: CGPoint, steps: Int = 24) async throws {
        for step in 1...steps {
            let share = CGFloat(step) / CGFloat(steps)
            try mouse(.leftMouseDragged, CGPoint(x: from.x + (to.x - from.x) * share, y: from.y + (to.y - from.y) * share))
            try await wait(8)
        }
    }

    /// Takes one and goes with it to another. On the way the others move, so it looks again where that one is now.
    @discardableResult
    func carry(_ id: String, to target: String, _ share: CGFloat = 0.5) async throws -> CGPoint {
        let from = try await take(id)
        let first = try point(target, share)
        try await drag(from: from, to: first)
        try #require(list.drag.isDragging, "nothing is in the air")
        var at = first
        for _ in 0..<3 {
            try await wait(60)
            let now = try point(target, share)
            if abs(now.x - at.x) + abs(now.y - at.y) < 1 { break }
            try await drag(from: at, to: now, steps: 8)
            at = now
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
    all.group([key(3), key(4), key(5), key(6)], as: ListRow(id: "g100", isGroup: true, name: "Launch", colour: "#7C4DFF", icon: "sparkles", isFolded: true))
    all.group([key(8), key(9)], as: ListRow(id: "g101", isGroup: true, name: "Research", colour: "#14A5A5", icon: "book.fill", isFolded: true))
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
        #expect(order(stage) == before && stage.list.drag.now == nil)
        #expect(stage.targets == [[Made.ai(1).id]], "it chooses whom to talk to, as before")
        stage.list.group([key(2), key(3)])
        await stage.list.settled()
        stage.list.naming = nil
        try await stage.wait(500)
        let group = try #require(firstGroup(stage.list)?.id)
        #expect(stage.list.arrangement.row(group)?.isFolded == true)
        try await stage.press(try stage.point(group, 0.8))
        #expect(stage.list.arrangement.row(group)?.isFolded == false, "a click opens the group")
        try await stage.press(try stage.point(group, 0.8))
        #expect(stage.list.arrangement.row(group)?.isFolded == true, "and folds it")
    }

    @Test func aClickOpensTheMicrophoneAndSaysWhoHearsYou() async throws {
        let stage = try await Stage(Made.ais(6))
        defer { stage.close() }
        stage.letsYouTalk()
        try await withAScreenReader {
            let quiet = stage.window.frame.height
            #expect(stage.says("Message everyone…"))
            try await stage.choose(0)
            #expect(stage.mic.isOpen && stage.says("Ada hears you…") && !stage.says("Message Ada…"))
            try stage.picture("talk-hears-you")
            try await stage.takes("turn_talk")
            #expect(stage.mic.isOpen && stage.targets == [[Made.ai(0).id]], "whoever takes turns stays chosen")
            #expect(stage.says("Ada hears you…") && stage.says("Stop listening") && !stage.says("Dictate message"))
            #expect(stage.window.frame.height == quiet, "nothing jumps")

            let long = "Can you look at the login page and then at everything else that is slow on a Tuesday, and tell me what you would do about it first"
            try await stage.hears(long)
            #expect(stage.says(long) && stage.box?.stringValue == "", "the words so far are never in the draft")
            #expect(stage.window.frame.height == quiet, "however long it is")
            try stage.picture("talk-while-speaking")
            stage.state.session?.handle(Envelope(type: EventType.labelUpdated, ts: 0, data: ["label": "Listening"]))
            try await stage.wait(100)
            #expect(stage.says("Ada hears you…"), "an um came to nothing, and its words are gone")
            stage.state.handleCoordinatorActivityEvent(type: "room:message_delivered", payload: [
                "text": "Can you help?", "modality": "voice", "targets": [Made.ai(0).id], "target_count": 1, "delivered": true,
            ])
            try await stage.wait(100)
            #expect(stage.says("Ada got it: Can you help?"))
            try stage.picture("talk-got-it")

            try await stage.choose(1)
            #expect(stage.mic.isOpen && stage.says("Boris hears you…"), "and what somebody else got is no news here")
            stage.state.setMicMuted(true)
            try await stage.wait(100)
            #expect(stage.says("Nobody hears you while the microphone is muted…"))
            stage.state.setMicMuted(false)
            stage.state.session?.handle(Envelope(type: EventType.liveState, ts: 0, data: ["on": false, "reason": "quiet"]))
            try await stage.wait(300)
            #expect(!stage.mic.isOpen && stage.says("Message Boris…") && stage.says("Dictate message"))
        }
    }

    @Test func onlyWhoeverSpeaksWhileListeningStaysInTheOtherMode() async throws {
        for streams in [false, true] {
            var ais = Made.ais(6)
            ais[0].hasStreamSlot = streams
            let stage = try await Stage(ais)
            defer { stage.close() }
            stage.letsYouTalk()
            try await stage.choose(0)
            #expect(stage.mic.isOpen && stage.targets == [[Made.ai(0).id]])
            try await stage.takes("live_duplex")
            #expect(stage.mic.isOpen && stage.targets.last == (streams ? [Made.ai(0).id] : []))
            stage.state.setLive(false)
            try await stage.wait(300)
            #expect(stage.targets.last == [Made.ai(0).id], "and whoever was left out comes back")
        }
    }

    @Test func itSaysHowManyHearYou() {
        #expect(PopoverView.whoHears([]) == "Say a name, or click somebody…")
        #expect(PopoverView.whoHears(["Ada"]) == "Ada hears you…")
        #expect(PopoverView.whoHears(["Ada", "Boris"]) == "2 AIs hear you…")
    }

    @Test func theFirstLetterClosesTheMicrophoneUnlessYouSpoke() async throws {
        for hasSpoken in [false, true] {
            let stage = try await Stage(Made.ais(6))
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
        let stage = try await Stage(Made.ais(6))
        defer { stage.close() }
        stage.letsYouTalk()
        for isOpen in [false, true] {
            if isOpen {
                stage.state.pressedByAnAI = { false }
                try await stage.choose(0)
                try #require(stage.mic.isOpen)
            }
            stage.state.pressedByAnAI = { true }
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
            try await presses("Live")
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
        let stage = try await Stage(Made.ais(6))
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

    @Test func aSecondClickOnTheSameOneClosesIt() async throws {
        let stage = try await Stage(Made.ais(6))
        defer { stage.close() }
        stage.letsYouTalk()
        for isOpen in [true, false] {
            try await stage.choose(0)
            #expect(stage.mic.isOpen == isOpen)
        }
        #expect(stage.targets == [[Made.ai(0).id], []])
    }

    /// The list scrolls and nothing around it does, so the search above it and a notice below it can always be seen.
    @Test func theWholeListGivesWayToANotice() async throws {
        let stage = try await Stage(Made.ais(42))
        defer { stage.close() }
        func scrolling() -> [NSScrollView] {
            found(NSScrollView.self, in: stage.window.contentView).filter { ($0.documentView?.frame.height ?? 0) > $0.contentView.bounds.height + 1 }
        }
        stage.list.isWhole = true
        try await stage.wait(600)
        let alone = try #require(scrolling().first?.frame.height)
        #expect(scrolling().count == 1 && abs(alone - AIWholeList.maxHeight) < 1, "\(scrolling().map(\.frame))")
        stage.state.shortcutNote = "Another app has the shortcut ⌥Space. Choose a different one in Settings, under Shortcuts."
        try await stage.wait(600)
        let beside = try #require(scrolling().first?.frame.height)
        #expect(scrolling().count == 1 && beside < alone && beside > AIWholeList.leastHeight, "\(scrolling().map(\.frame))")
        #expect(stage.window.frame.height <= PopoverView.maxListHeight)
        try stage.picture("menu-whole-list-with-a-notice")
    }

    /// The first group brings room above every tile, also above those that did not change.
    @Test func everyTileStandsOnOneLine() async throws {
        let stage = try await Stage(Made.ais(6))
        defer { stage.close() }
        func roomAboveTheFirst() throws -> CGFloat {
            let strip = try #require(stage.sight), tile = try #require(stage.probe.places[Made.ai(0).id]?())
            let frame = stage.window.convertToScreen(strip.convert(strip.bounds, to: nil))
            return tile.minY - (CGDisplayBounds(CGMainDisplayID()).height - frame.maxY)
        }
        let before = try roomAboveTheFirst()
        stage.list.group([key(2), key(3)])
        await stage.list.settled()
        stage.list.naming = nil
        try await stage.wait(500)
        let after = try roomAboveTheFirst()
        #expect(abs(after - before - Theme.Space.s4) < 0.5, "\(before) and then \(after)")
    }

    @Test func aTileDroppedBetweenTwoStaysThere() async throws {
        let stage = try await Stage(Made.ais(8))
        defer { stage.close() }
        let from = try await stage.take(key(0))
        let to = try stage.point(key(2), 0.9)
        try await stage.drag(from: from, to: to)
        #expect(stage.list.drag.isDragging)
        try await stage.letGo(to)
        #expect(stage.list.drag.now == nil)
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
        #expect(order(stage) == before && stage.list.drag.now == nil)
        #expect(!stage.service.asked.contains { $0["op"] as? String == "lists_move" })
    }

    @Test func heldOverAnotherTheTwoAreAGroup() async throws {
        let stage = try await Stage(Made.ais(8))
        defer { stage.close() }
        let from = try await stage.take(key(0))
        let to = try stage.point(key(1))
        try await stage.drag(from: from, to: to)
        // A busy Mac takes longer for the way than the pointer has to rest.
        if isAlone { #expect(stage.list.drag.now?.lit == nil, "only passing lights nothing") }
        try await stage.wait(700)
        #expect(stage.list.drag.now?.lit == key(1))
        try await stage.letGo(to)
        let group = try #require(firstGroup(stage.list))
        #expect(stage.list.arrangement.inside(group.id).map(\.id) == [key(1), key(0)])
        #expect(group.name == "Boris & Ada" && group.colour != nil && stage.list.naming == group.id)
        let editor = found(NSTextView.self, in: stage.window.contentView).first { $0.isFieldEditor }
        #expect(editor?.string == "Boris & Ada")
        #expect(editor?.selectedRange() == NSRange(location: 0, length: 11), "ready to be typed over")
        try stage.picture("strip-named-light")
    }

    @Test func intoAGroupAndOutOfIt() async throws {
        let stage = try await Stage(Made.ais(8)) { service in
            var all = AIArrangement((0..<8).map { ListRow(id: key($0), isGroup: false) })
            all.group([key(1), key(2)], as: ListRow(id: "g100", isGroup: true, name: "Launch", colour: "#7C4DFF", isFolded: true))
            service.lists["ais-main"] = all
        }
        defer { stage.close() }
        var to = try await stage.carry(key(0), to: "g100")
        try await stage.wait(300)
        try await stage.letGo(to)
        #expect(stage.list.arrangement.inside("g100").map(\.id) == [key(1), key(2), key(0)])

        stage.list.fold("g100", false)
        await stage.list.settled()
        try await stage.wait(600)
        to = try await stage.carry(key(2), to: key(3), 0.15)
        try await stage.letGo(to)
        #expect(stage.list.arrangement.inside("g100").map(\.id) == [key(1), key(0)])
        #expect(order(stage) == ["g100", key(1), key(0), key(2), key(3), key(4), key(5), key(6), key(7)])
    }

    /// The whole list, at any depth: into a group in a group, and up out of both.
    @Test func inTheWholeListItNests() async throws {
        let stage = try await Stage(Made.ais(5)) { service in
            var all = AIArrangement((0..<5).map { ListRow(id: key($0), isGroup: false) })
            all.group([key(2)], as: ListRow(id: "g101", isGroup: true, name: "Art", colour: "#EC4899"))
            all.group([key(1), "g101"], as: ListRow(id: "g100", isGroup: true, name: "Launch", colour: "#7C4DFF"))
            service.lists["ais-main"] = all
        }
        defer { stage.close() }
        stage.list.isWhole = true
        try await stage.wait(600)
        var to = try await stage.carry(key(0), to: "g101")
        try await stage.wait(700)
        try await stage.letGo(to)
        #expect(stage.list.arrangement.inside("g101").map(\.id) == [key(2), key(0)])
        #expect(stage.list.arrangement.above(key(0)) == ["g101", "g100"])
        to = try await stage.carry(key(2), to: key(4), 0.9)
        try await stage.letGo(to)
        #expect(order(stage) == ["g100", key(1), "g101", key(0), key(3), key(4), key(2)])
        #expect(stage.list.arrangement.row(key(2))?.parent == nil)
    }

    @Test func theAppsOwnEventsReachTheDrag() async throws {
        let stage = try await Stage(Made.ais(4))
        defer { stage.close() }
        let from = try stage.point(key(0))
        for (type, x) in [(NSEvent.EventType.leftMouseDown, CGFloat(0)), (.leftMouseDragged, 3), (.leftMouseDragged, 30)] {
            let event = try #require(NSEvent.mouseEvent(
                with: type, location: CGPoint(x: from.x + x, y: from.y), modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: stage.window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1
            ))
            NSApp.sendEvent(event)
        }
        print("MEASURED a press sent through the app starts a drag: \(stage.list.drag.isDragging)")
        stage.list.drag.cancel()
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
        let tile = try stage.point(key(2), 0)
        let sight = try #require(stage.sight)
        let low = sight.convert(CGPoint(x: 0, y: sight.bounds.height - 12), to: nil).y
        try await stage.press(CGPoint(x: tile.x + 16, y: low))
        #expect(!stage.state.showsAllRooms && stage.state.activeRoomID == "studio")
        #expect(stage.list.place == .room("studio"))
    }

    /// 100 AIs in 8 groups, one of them dragged back and forth.
    @Test(arguments: [false, true]) func aDragKeepsUp(_ whole: Bool) async throws {
        let stage = try await Stage(Made.ais(100), still: false) { service in
            var all = AIArrangement((0..<100).map { ListRow(id: key($0), isGroup: false) })
            for group in 0..<8 {
                all.group((0..<6).map { key(group * 12 + $0) }, as: ListRow(id: "g10\(group)", isGroup: true, name: "Group \(group)", colour: "#7C4DFF", isFolded: group % 2 == 1))
            }
            service.lists["ais-main"] = all
        }
        defer { stage.close() }
        stage.list.isWhole = whole
        try await stage.wait(900)
        let still = try await turns(120) {}
        let from = try await stage.take(key(0))
        let clip = try #require(stage.sight?.enclosingScrollView)
        let seen = clip.convert(clip.bounds, to: nil)
        let (low, high) = whole ? (seen.minY + 10, seen.maxY - 10) : (seen.minX + 10, seen.maxX - 10)
        var gaps = Set<Int>(), inTheAir = 0, atTheEnd = 0, at = from, way: CGFloat = 1
        let built = stage.probe.built.count
        func move() throws {
            var along = (whole ? at.y : at.x) + way * 9
            if along > high || along < low {
                // A while at each end, where the list goes along.
                along = min(high, max(low, along))
                atTheEnd += 1
                if atTheEnd == 40 { (atTheEnd, way) = (0, -way) }
            }
            if whole { at.y = along } else { at.x = along }
            try stage.mouse(.leftMouseDragged, at)
            if let gap = stage.list.drag.now?.gap { gaps.insert(gap) }
            inTheAir += stage.list.drag.isDragging ? 1 : 0
        }
        let dragged = try await turns(300, move)
        var loads = [0.0, 0.0, 0.0]
        getloadavg(&loads, 3)
        let place = whole ? "whole list" : "strip"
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
            look.arguments = ["\(ProcessInfo.processInfo.processIdentifier)", "4", "2", "-mayDie", "-file", "\(pictures)/sample-drag-\(whole ? "list" : "strip").txt"]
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

    @Test(arguments: [false, true]) func picturesOfTheStrip(_ dark: Bool) async throws {
        guard pictures != nil else { return }
        let side = dark ? "dark" : "light"
        let stage = try await Stage(Made.ais(14), dark: dark) { twoGroups($0) }
        defer { stage.close() }
        try stage.picture("strip-groups-\(side)")
        stage.list.fold("g100", false)
        await stage.list.settled()
        try await stage.wait(700)
        try stage.picture("strip-open-\(side)")
        stage.list.fold("g100", true)
        await stage.list.settled()
        try await stage.wait(700)

        stage.scroll(to: 170)
        try await stage.wait(200)
        let from = try await stage.carry(key(0), to: "g101", 0.1)
        try await stage.drag(from: from, to: CGPoint(x: from.x, y: from.y + 5), steps: 4)
        try await stage.wait(500)
        try stage.picture("strip-drag-\(side)")
        stage.list.drag.cancel()
        try await stage.letGo(from)
        let over = try await stage.carry(key(2), to: key(0))
        try await stage.wait(900)
        try stage.picture("strip-held-over-\(side)")
        #expect(stage.list.drag.now?.lit == key(0))
        stage.list.drag.cancel()
        try await stage.letGo(over)
        stage.scroll(to: 0)

        service(stage).change("group", ["room": "main", "rows": [key(0), key(2)], "name": "Today", "colour": "#F97316"], by: "Axel", says: "Axel put 2 AIs into “Today”")
        await stage.list.settled()
        try await stage.wait(700)
        try stage.picture("undo-\(side)")
    }

    private func service(_ stage: Stage) -> ListService { stage.service }

    @Test(arguments: [false, true]) func picturesOfTheWholeList(_ dark: Bool) async throws {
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
        stage.list.isWhole = true
        try await stage.wait(700)
        try stage.picture("list-\(side)")
        let shown = stage.list.arrangement.rows.map(\.id)
        stage.list.choose(key(0), adding: false, through: false, of: shown)
        stage.list.choose(key(2), adding: true, through: false, of: shown)
        stage.list.choose(key(3), adding: true, through: false, of: shown)
        try await stage.wait(500)
        try stage.picture("list-chosen-\(side)")
        stage.list.chooseNone()
        try await stage.wait(500)
        let to = try await stage.carry(key(0), to: "g101")
        try await stage.wait(600)
        try stage.picture("list-drag-\(side)")
        #expect(stage.list.drag.now?.lit == "g101")
        stage.list.drag.cancel()
        try await stage.letGo(to)
        stage.scroll(to: 4000)
        try await stage.wait(400)
        try stage.picture("list-ready-made-\(side)")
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
        let nest = AIArrangement.nest + "ai:t3:boris"
        try await stage.press(try stage.point(nest, 0.8))
        #expect(stage.list.arrangement.row(nest)?.isFolded == false, "a click opens it")
        try stage.picture("helpers-open-\(side)")
        stage.list.isWhole = true
        try await stage.wait(700)
        try stage.picture("helpers-list-\(side)")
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
        try stage.picture("rooms-strip-\(side)")
        stage.list.isWhole = true
        try await stage.wait(600)
        try stage.picture("rooms-list-\(side)")
    }

    @Test(arguments: [false, true]) func picturesOfFewAndMany(_ dark: Bool) async throws {
        guard pictures != nil else { return }
        let side = dark ? "dark" : "light"
        for (name, ais) in [("one", Made.ais(1)), ("forty", Made.ais(40))] {
            let stage = try await Stage(ais, dark: dark)
            try stage.picture("\(name)-strip-\(side)")
            stage.list.isWhole = true
            try await stage.wait(600)
            try stage.picture("\(name)-list-\(side)")
            stage.close()
        }
        var long = Made.ais(4)
        long[0].name = "Wolfeschlegelsteinhausenbergerdorff"
        let stage = try await Stage(long, dark: dark) { service in
            var all = AIArrangement((0..<4).map { ListRow(id: key($0), isGroup: false) })
            all.group([key(1), key(2)], as: ListRow(id: "g100", isGroup: true, name: "Everything we still want to do before the spring release", colour: "#2563EB", icon: "leaf.fill", isFolded: true, isPinned: true))
            service.lists["ais-main"] = all
        }
        try stage.picture("long-strip-\(side)")
        stage.list.isWhole = true
        try await stage.wait(600)
        try stage.picture("long-list-\(side)")
        stage.close()
    }
}
}
