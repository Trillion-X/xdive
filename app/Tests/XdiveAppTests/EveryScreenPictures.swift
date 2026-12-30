import AppKit
import MomentMaker
import MomentStage
import SharedCameraBus
import Metal
import QuartzCore
import ScreenLookMacChrome
import SwiftUI
import Testing
@testable import XdiveApp
@testable import XdiveClient
import XdiveCore
import XdiveRoomKit

/// Every screen xdive can show, in its states, light and dark, drawn into the folder that XDIVE_SHOTS names:
///
///     XDIVE_SHOTS=/some/folder swift test --filter EveryScreenPictures
///
/// Each file is named after the screen's address: `task-card--asks--dark.png`. No window opens, nothing is captured, and
/// every name in them is made up.
@MainActor @Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["XDIVE_SHOTS"] != nil, "Draws only when XDIVE_SHOTS names a folder"))
struct EveryScreenPictures {
    static let folder = ProcessInfo.processInfo.environment["XDIVE_SHOTS"].map { URL(fileURLWithPath: $0) }
    /// Draws only the screens whose name starts so.
    static let only = ProcessInfo.processInfo.environment["XDIVE_SHOTS_ONLY"] ?? ""

    /// What stands around a screen when a person sees it.
    enum Ground { case bubble, card, none }

    // MARK: How a picture is made

    func draw(_ name: String, _ ground: Ground = .card, size: CGSize? = nil, turns: Int = 6, still: Bool = true, waits: Double = 0, @ViewBuilder _ screen: () throws -> some View) async throws {
        guard Self.folder != nil, name.hasPrefix(Self.only) else { return }
        for dark in [false, true] {
            let screen = AnyView(try screen())
            let around = ZStack {
                if ground != .none { Color(nsColor: dark ? NSColor(red: 0.07, green: 0.08, blue: 0.13, alpha: 1) : NSColor(red: 0.91, green: 0.89, blue: 0.84, alpha: 1)) }
                Group {
                    switch ground {
                    case .bubble:
                        // As the hover popover pads it, with room for the triangle above.
                        screen.environment(\.bubbleInsets, PopoverBubbleShape.insets).padding(PopoverBubbleShape.insets).padding(.top, PopoverBubbleShape.defaultArrowHeight - 2)
                            .popoverBubble(PopoverBubbleShape(), blurs: false).padding(28)
                    case .card:
                        screen.background(Color(nsColor: .windowBackgroundColor)).clipShape(RoundedRectangle(cornerRadius: 13, style: .continuous))
                            .shadow(color: .black.opacity(dark ? 0.5 : 0.18), radius: 18, y: 8).padding(28)
                    case .none: screen
                    }
                }
            }
            .environment(\.colorScheme, dark ? .dark : .light)
            .environment(\.popoverShotStatic, still)
            .environment(\.livingAvatarStatic, true)
            .environment(\.profileShotStatic, still)
            // What rises into its place stands there at once.
            .transaction { $0.disablesAnimations = true }
            let window = hidden(around, size: size ?? CGSize(width: 400, height: 300))
            window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            try await settle(window, turns)
            if waits > 0 {
                try await Task.sleep(for: .seconds(waits))
                try await settle(window, 2)
            }
            let host = try #require(window.contentView)
            if size == nil {
                window.setContentSize(host.fittingSize)
                try await settle(window, 2)
            }
            try save(host, "\(name)--\(dark ? "dark" : "light")")
        }
    }

    /// A window with its title bar, as macOS draws it when it isn't in front.
    func draw(window name: String, turns: Int = 8, _ make: () throws -> NSWindow) async throws {
        guard Self.folder != nil, name.hasPrefix(Self.only) else { return }
        for dark in [false, true] {
            let window = try make()
            window.isReleasedWhenClosed = false
            window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            try await settle(window, turns)
            let whole = try #require(window.contentView?.superview ?? window.contentView)
            whole.layoutSubtreeIfNeeded()
            // The graphics chip leaves a window's frame empty.
            let picture = try #require(whole.bitmapImageRepForCachingDisplay(in: whole.bounds))
            whole.cacheDisplay(in: whole.bounds, to: picture)
            try write(picture, "\(name)--\(dark ? "dark" : "light")")
        }
    }

    func save(_ view: NSView, _ name: String) throws {
        view.layoutSubtreeIfNeeded()
        try write(try #require(Self.drawn(view), "\(name)"), name)
    }

    func write(_ picture: NSBitmapImageRep, _ name: String) throws {
        let folder = try #require(Self.folder)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try picture.representation(using: .png, properties: [:])?.write(to: folder.appendingPathComponent("\(name).png"))
    }

    private static let chip = MTLCreateSystemDefaultDevice().flatMap { device in device.makeCommandQueue().map { (device, $0) } }

    /// The view as the graphics chip draws it on a screen, without a screen. `cacheDisplay` draws a symbol with several
    /// layers in plain white, and leaves out whatever only the chip can draw.
    static func drawn(_ view: NSView, scale: CGFloat = 2, background: NSColor? = .windowBackgroundColor) -> NSBitmapImageRep? {
        guard let (device, queue) = chip, let layer = view.layer else { return nil }
        let wide = Int(view.bounds.width * scale), high = Int(view.bounds.height * scale)
        let paper = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: wide, height: high, mipmapped: false)
        (paper.usage, paper.storageMode) = ([.renderTarget, .shaderRead], .shared)
        guard let texture = device.makeTexture(descriptor: paper), let colours = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        let renderer = CARenderer(mtlTexture: texture, options: [kCARendererColorSpace: colours, kCARendererMetalCommandQueue: queue])
        let root = CALayer(), home = layer.superlayer, place = (layer.anchorPoint, layer.position, layer.transform)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        root.frame = CGRect(x: 0, y: 0, width: wide, height: high)
        view.effectiveAppearance.performAsCurrentDrawingAppearance { root.backgroundColor = (background ?? .clear).cgColor }
        layer.removeFromSuperlayer()
        root.addSublayer(layer)
        (layer.anchorPoint, layer.position, layer.transform) = (.zero, .zero, CATransform3DMakeScale(scale, scale, 1))
        CATransaction.commit()
        (renderer.layer, renderer.bounds) = (root, root.bounds)
        CATransaction.flush()
        renderer.beginFrame(atTime: CACurrentMediaTime(), timeStamp: nil)
        renderer.addUpdate(renderer.bounds)
        renderer.render()
        renderer.endFrame()
        let last = queue.makeCommandBuffer()
        last?.commit()
        last?.waitUntilCompleted()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.removeFromSuperlayer()
        (layer.anchorPoint, layer.position, layer.transform) = place
        home?.addSublayer(layer)
        CATransaction.commit()
        var pixels = [UInt8](repeating: 0, count: wide * high * 4)
        texture.getBytes(&pixels, bytesPerRow: wide * 4, from: MTLRegionMake2D(0, 0, wide, high), mipmapLevel: 0)
        guard let picture = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: wide, pixelsHigh: high, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                             colorSpaceName: .deviceRGB, bytesPerRow: wide * 4, bitsPerPixel: 32), let out = picture.bitmapData else { return nil }
        // The chip counts rows from below, and blue comes first.
        for row in 0 ..< high {
            for column in 0 ..< wide {
                let from = ((high - 1 - row) * wide + column) * 4, to = (row * wide + column) * 4
                (out[to], out[to + 1], out[to + 2], out[to + 3]) = (pixels[from + 2], pixels[from + 1], pixels[from], background == nil ? pixels[from + 3] : 255)
            }
        }
        return picture.retagging(with: .sRGB)
    }

    // MARK: Who is there

    static func ai(_ name: String, _ provider: String, _ work: String? = nil, speaking: Bool = false, model: String? = nil, harness: String? = nil, title: String? = nil) -> ActorSeen {
        ActorSeen(id: "present:\(name.lowercased())", name: name, voice: "af_heart", working_on: work, speaking: speaking, provider: provider, on_call: true,
                  model: model, sessionTitle: title, lifecycle: "active", harnessId: harness)
    }
    static let ada = ai("Ada", "claude", "Cutting the edit", speaking: true, model: "claude-opus-5-6", harness: "claude-code", title: "Cut the forehand edit")
    static let theo = ai("Theo", "openai", "Running the tests", model: "gpt-6-luna", harness: "codex", title: "Check the release build")
    static let mina = ai("Mina", "gemini", nil, model: "gemini-4-pro", harness: "t3-code", title: "Plan the launch week")
    static let eight = [ada, theo, mina] + [("Juno", "cursor"), ("Rex", "windsurf"), ("Nova", "claude"), ("Kai", "openai"), ("Ivy", "goose")].map { ai($0.0, $0.1, "Watching the deploy") }

    func state(_ people: [ActorSeen] = [Self.ada, Self.theo, Self.mina]) throws -> AppState {
        let state = try OpenedScreensTests().sampleState(in: "ai.xdive.tests.every-screen")
        state.status = .connected
        state.label = .idle
        state.actors = people
        state.consent = Disclosure.Consent(accepted: [])
        state.controlSocketSend = { _, _, _ in ["ok": true] }
        return state
    }

    static func step(_ line: String, _ text: String, _ status: Step.Status) -> Step { Step(id: text, line: line, text: text, status: status) }

    static func task(_ title: String, _ steps: [Step], state: String = "active", began: Double = -6, ended: Double? = nil) -> TaskRecord {
        var task = TaskRecord(id: title, title: title, state: state, started: Date().addingTimeInterval(began), ended: ended.map { Date().addingTimeInterval($0) }, mode: "background")
        task.steps = steps
        return task
    }

    static let steps = [step("say \"search for Jev\"", "Heard \"search for Jev\"", .done), step("click search field", "Clicked the search field", .done),
                        step("type \"Jev\"", "Typed \"Jev\"", .done), step("press Search", "Press Search", .waiting), step("done \"Check\"", "Check the results", .todo)]

    @Test func menuBarBrandMark() async throws {
        for listening in [false, true] {
            try await draw("menu-bar-mark--\(listening ? "listening" : "idle")", .none,
                           size: CGSize(width: 80, height: 24)) {
                MenuBarMarkPicture(listening: listening)
            }
        }
    }

    private struct MenuBarMarkPicture: View {
        @Environment(\.colorScheme) private var scheme
        let listening: Bool

        var body: some View {
            Image(nsImage: StatusIcon.image(isHeard: listening))
                .renderingMode(listening ? .original : .template)
                .resizable().interpolation(.high).frame(width: 20, height: 20)
                .foregroundStyle(scheme == .dark ? .white : .black)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(scheme == .dark ? Color(white: 0.15) : Color(white: 0.95))
        }
    }

    // MARK: The panel in the menu bar

    @Test func thePanel() async throws {
        func panel(_ name: String, people: [ActorSeen] = [Self.ada, Self.theo, Self.mina], chat: Bool = false, steps: Bool = false, add: Bool = false, draft: String = "", mention: Bool = false,
                   arrow: Bool = true, waits: Double = 0, _ set: (AppState) -> Void = { _ in }) async throws {
            let state = try state(people)
            set(state)
            try await draw(name, .none, waits: waits) {
                PopoverView(state: state, maximumHeight: 900, initialStepsExpanded: steps, initialRoomChatExpanded: chat, initialAddPeerExpanded: add, initialMentionPickerOpen: mention,
                            initialInlineChatDraft: draft, showArrow: arrow, isFloating: !arrow, onToggleDock: {})
                    .padding(28).background(Color(nsColor: .underPageBackgroundColor))
            }
        }
        try await panel("menu-bar-popover")
        try await panel("menu-bar-popover--nobody", people: []) { $0.peerCatalog = Self.catalog }
        try await panel("menu-bar-popover--nobody-installed", people: []) { $0.peerCatalog = PeerCatalogPayload() }
        try await panel("menu-bar-popover--live-deaf") { ($0.listening, $0.voiceCaptureMode, $0.overlay.model.micLevel) = (true, .liveDuplex, 0.7) }
        try await panel("menu-bar-popover--eight", people: Self.eight)
        try await panel("menu-bar-popover--listening") { ($0.listening, $0.voiceCaptureMode, $0.overlay.model.micLevel) = (true, .turnDictate, 0.5) }
        var listener = Self.ada
        listener.hasStreamSlot = true
        var mixed = Self.mina
        mixed.capabilities = ["continuous_listen", "concurrent_respond"]
        try await panel("menu-bar-popover--mixed", people: [Self.ada, mixed])
        try await panel("menu-bar-popover--live", people: [listener]) { ($0.listening, $0.voiceCaptureMode, $0.overlay.model.micLevel) = (true, .liveDuplex, 0.5) }
        try await panel("floating-command-panel", arrow: false)
        try await panel("connection-notice--failed", people: []) { $0.status = .unreachable(AppState.noService) }
        try await panel("connection-notice--port", people: []) { ($0.status, $0.brainNote) = (.unreachable("x"), BrainLaunch.foreignListenerNote()) }
        try await panel("connection-notice--named", people: []) { ($0.status, $0.brainNote) = (.unreachable("x"), BrainLaunch.foreignListenerNote(program: "Studio")) }
        try await panel("connection-notice--starting", people: [], waits: 1.2) { ($0.status, $0.brainNote) = (.connecting, "Starting xdive") }
        try await panel("talk-moved-notice") { $0.talkMovedNote = "Talk moved to Control and Option, because another app uses Option and Space." }
        try await panel("talk-moved-notice--taken") { $0.shortcutNote = "Another app uses Control and Option." }
        try await panel("update-notice") { $0.updateNote = "xdive 1.4 is ready" }
        try await panel("problem-or-answer-card") { ($0.answer, $0.answerIsProblem) = ("The page didn't answer. Check that you're online, then try again.", true) }
        try await panel("problem-or-answer-card--permission") { ($0.answer, $0.answerIsProblem) = ("Screen Recording is off for xdive.", true) }
        try await panel("peer-decision-card") {
            $0.pendingDecisions = [CoordinatorDecisionItem(id: "d1", title: "Keep the old API for one more release?", summary: "Two apps still call it. Taking it out breaks them until they update.",
                                                           madeBy: Self.theo.id, actorName: "Theo", choices: [.init(id: "yes", label: "Keep it", kind: "choose"), .init(id: "no", label: "Take it out", kind: "choose")])]
        }
        try await panel("chat-composer--writing", draft: "Check on @Ada and @Theo")
        try await panel("chat-composer--who", draft: "@", mention: true)
        try await panel("task-card") { $0.tasks = [Self.task("Search for Jev", Self.steps.prefix(3) + [Self.step("press Search", "Press Search", .todo)])] }
        try await panel("task-card--asks") { $0.tasks = [Self.task("Search for Jev", Self.steps)] }
        try await panel("task-card--steps", steps: true) { $0.tasks = [Self.task("Search for Jev", Self.steps)] }
        try await panel("room-messages", chat: true) {
            $0.coordinatorMessages = [("You", true, "Can somebody check the release build?"), ("Theo", false, "On it. The tests take about four minutes."), ("Ada", false, "The edit is cut. I'm rendering it now.")]
                .enumerated().map { .init(id: "\($0.offset)", isUser: $0.element.1, senderName: $0.element.0, text: $0.element.2, partial: false, modality: "text", timestamp: Date(timeIntervalSince1970: 1_766_600_000 + Double($0.offset) * 60)) }
        }
        try await panel("add-peer--loading", add: true, waits: 1.2)
        try await panel("add-peer", add: true) { $0.peerCatalog = Self.catalog }
    }

    static let catalog = PeerCatalogPayload(groups: [
        PeerCatalogGroup(kind: "coding", label: "Coding", items: [
            PeerCatalogItem(id: "claude-code", name: "Claude Code", harnessKind: "coding", provider: "claude", installed: true),
            PeerCatalogItem(id: "codex", name: "Codex", harnessKind: "coding", provider: "openai", installed: true),
            PeerCatalogItem(id: "gemini-cli", name: "Gemini CLI", harnessKind: "coding", provider: "gemini", installed: true),
            PeerCatalogItem(id: "opencode", name: "OpenCode", harnessKind: "coding", provider: "opencode", installed: true),
            PeerCatalogItem(id: "cursor", name: "Cursor", harnessKind: "coding", provider: "cursor", installed: false)]),
        PeerCatalogGroup(kind: "voice", label: "Voice", items: [PeerCatalogItem(id: "gemini-live", name: "Gemini Live", harnessKind: "voice", modalities: ["duplex_audio"], provider: "gemini", installed: true)]),
    ])

    @Test func theSmallCards() async throws {
        let state = try state()
        let panel = PopoverView(state: state)
        state.rooms = [RoomSummary(id: "main", name: "Main", peerCount: 3), RoomSummary(id: "launch", name: "Launch week", peerCount: 5), RoomSummary(id: "studio", name: "Studio", peerCount: 1)]
        try await draw("room-switcher", .none) { panel.roomSwitcherCard.frame(width: 320).padding(28).background(Color(nsColor: .underPageBackgroundColor)) }
        var listener = Self.mina
        listener.capabilities = ["continuous_listen", "concurrent_respond"]
        let mixed = try self.state([Self.ada, listener])
        try await draw("filter-popover", .bubble) { PopoverView(state: mixed).kindFilterList }
        try await draw("drops-inbox-popover--empty", .bubble) { panel.dropsInboxPopoverView }
        state.dropsInbox = [("person:sam-lee", "Notes for the review on Monday, and the two photos from the court"), ("ai:theo", "The build log")].enumerated().map {
            LocketDropItem(id: "\($0.offset)", fromActorID: $0.element.0, toActorID: "actor:local", payloadKind: "text", text: $0.element.1, hasImage: false, strokeCount: 0, deliveredChannel: "inbox", acked: false, createdAt: nil)
        }
        try await draw("drops-inbox-popover", .bubble) { PopoverView(state: state).dropsInboxPopoverView }
        try await draw("quick-drop-popover") { panel.quickDropPopoverView(for: Self.ada) }
        for (name, link, offline) in [("", "https://join.goxdive.com/r/room-4821-live#t=default-cap&k=preview-e2ee-key", false), ("--starting", nil, false), ("--offline", nil, true)] as [(String, String?, Bool)] {
            let share = LiveSurfaceShareController(transport: { _ in ["ok": true] })
            (share.shareLink, share.isOffline) = (link, offline)
            try await draw("invite-popover\(name)", .bubble) {
                InviteHoverPopoverView(surfaceShare: share, roomDisplayName: state.activeRoomDisplayName, controlSocketPort: 1, inviteCopied: .constant(false), showShareQRPopover: .constant(false))
            }
        }
        try await draw("share-qr-popover") { ShareQRCodePopoverContent(link: "https://join.goxdive.com/r/room-4821-live#t=default-cap&k=preview-e2ee-key") }
        try await draw("screen-access-popover", .bubble) { PartyPresenceHoverContent(controller: PartyPresenceController(transport: { _ in ["ok": true] })) }
        try await draw("sound-mixer-popover", .bubble) {
            ScreenLookAudioMixerPanel(voiceMuted: .constant(false), voiceVolume: .constant(0.7), sfxMuted: .constant(true), sfxVolume: .constant(0.4), speaker: "Ada",
                                      peers: [Self.ada, Self.theo], mutedActorIDs: [Self.theo.id], onTogglePeerMute: { _ in })
        }
        try await draw("sound-mixer-popover--voice-muted", .bubble) {
            ScreenLookAudioMixerPanel(voiceMuted: .constant(true), voiceVolume: .constant(0.7), sfxMuted: .constant(false), sfxVolume: .constant(0.4))
        }
        try await draw("actor-open-in-popover", .bubble) { AgentOpenInPopover(actorName: "Ada", harnesses: OpenInHoverTests.harnesses, staticRender: true, onSelect: { _ in }) }
        try await draw("actor-open-in-popover--none", .bubble) { AgentOpenInPopover(actorName: "Ada", harnesses: [], staticRender: true, onChatHere: {}, onSelect: { _ in }) }
        try await draw("setting-help", .bubble) { SettingHelpPopoverCard(content: SettingsHelpCatalog.inputMode) }
        let chimes = ChimesAndSchedulesSettingsSection(store: ChimesAndSchedulesStore())
        try await draw("chime-sound-popover") { chimes.soundLibraryPopover(for: ChimeRuleItem(event_kind: "task_finished")) }
        try await draw("notifications-popover--empty", .bubble) { PopoverView.NoticeList(center: NoticeFeed().center, notices: BuddyModel(), onAction: { _, _, _ in }).frame(width: 340, height: 200) }
        try await draw("notifications-popover", .bubble) { PopoverView.NoticeList(center: Self.notices().center, notices: BuddyModel(), onAction: { _, _, _ in }).frame(width: 340, height: 420).environment(\.livingFaceStill, true) }
        let voiceChanged = BuddyModel()
        voiceChanged.tell(
            "Drew picked AmphionLive 1.0 to talk with you live.",
            details: ["Drew picked AmphionLive 1.0 to talk with you live.", "Drew picked Pokka Mini to speak."],
            id: AppState.voiceChangeNoticeID,
            mark: "m1",
            by: "drew",
            button: "Undo",
            close: "Keep",
            isQuiet: true
        ) { _ in nil }
        try await draw("notifications-popover--voice-change", .bubble) {
            PopoverView.NoticeList(center: Self.notices().center, notices: voiceChanged, onAction: { _, _, _ in })
                .frame(width: 340, height: 480)
                .environment(\.livingFaceStill, true)
        }
    }

    static func notices() -> NoticeFeed {
        let feed = NoticeFeed()
        func ai(_ id: String, _ title: String, _ provider: String, _ state: String, _ say: String) -> AIAtWork { AIAtWork(id: id, title: title, provider: provider, state: state, say: say) }
        feed.aisAtWork([ai("atlas", "Plan the launch week", "claude", "working", "Running tests"), ai("juno", "Fix the login page", "openai", "working", "Editing code")])
        feed.aisAtWork([ai("atlas", "Plan the launch week", "claude", "working", "Running tests"), ai("juno", "Fix the login page", "openai", "finished", "Done")])
        feed.decisionsPending([CoordinatorDecisionItem(id: "decision:kestrel", title: "Kestrel asks", summary: "Keep the old API for one more release?", actorName: "Kestrel",
                                                       choices: [.init(id: "yes", label: "Yes", kind: "choose"), .init(id: "no", label: "No", kind: "choose")])])
        feed.personSaid(id: "person:sam", name: "Sam", provider: nil, text: "Can you look at the drop notes?")
        return feed
    }

    // MARK: An AI's card, messages, what lies on the screen

    private struct ListSample: View {
        let thing: AIThing
        @Namespace var walk
        var body: some View {
            AIRoomsRowView(row: AIRoomsRow(thing: thing, side: .whole, measure: AIRoomsMeasure(width: 448)),
                           list: AIList(), hands: AIHands(), walk: walk).frame(width: 448)
        }
    }

    @Test func facesAndLogos() async throws {
        var arrivals = Arrivals()
        arrivals.add(Self.ai("Kofi", "antigravity", harness: "antigravity"), isNew: false)
        #expect(arrivals.title == "Kofi is back" && arrivals.line == "In Antigravity")
        for count in [1, 3] {
            if count == 3 {
                arrivals.add(Self.theo, isNew: true)
                arrivals.add(Self.mina, isNew: true)
            }
            try await draw("joined-card--\(count)", .none) {
                JoinedCard(arrivals: arrivals, onWriteTo: { _ in }, onQuiet: {}, onDismiss: {})
                    .frame(width: 348).padding(24).background(Color(nsColor: .underPageBackgroundColor))
            }
        }

        let crowd = (Self.eight + [Self.ai("Sol", "claude"), Self.ai("Lou", "codex")]).map { actor -> AIThing in
            var ai = AIInList(key: actor.id, actor: actor, face: actor.name)
            ai.needs = true
            return .ai(ai)
        }
        let group = AIGroupHere(row: ListRow(id: "group", isGroup: true), name: "Group", things: crowd)
        try await draw("ai-list-row--waiting-together") {
            ListSample(thing: .group(group)).padding(12).environment(\._accessibilityReduceMotion, true)
        }

        try await draw("small-faces", .none) {
            VStack(spacing: 16) {
                ForEach([20, 28], id: \.self) { size in
                    HStack(spacing: 12) {
                        ForEach(0..<9) { n in
                            LivingActorAvatar(actorId: "character-\(n + 1)-pose", size: CGFloat(size), styleOverride: .illustratedCharacter)
                        }
                    }
                }
            }.padding(20).background(Color(nsColor: .underPageBackgroundColor))
        }

        let suite = "ai.xdive.faces.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        for (word, state, say, question) in [
            ("needs-you", "needs-you", "Needs you", nil as String?),
            ("needs-you-question", "needs-you", "Needs you", "Which cut should I take?"),
            ("speaking", "working", "Editing", nil),
            ("broken", "failed", "The page didn’t answer.", nil),
            ("finished", "finished", "Done", nil)
        ] {
            let needs = state == "needs-you"
            var actor = word == "speaking" ? Self.ada : Self.theo
            actor.sessionId = "chat"
            let work = AIAtWork(id: "chat", state: state, kind: needs ? "ask" : "code", say: say, windows: ["Chat"])
            actor.question = question
            actor.activity = work
            try await draw("actor-hover-card--\(word)") { ActorHoverGlanceCard(actor: actor, connectedNames: [actor.name], needsAttention: needs) }
            var ai = AIInList(key: actor.id, actor: actor, face: actor.name)
            ai.needs = needs
            ai.marks = [actor.harnessId ?? "codex"]
            try await draw("ai-list-row--\(word)") { ListSample(thing: .ai(ai)).padding(12) }

            let cursors = LiveCursors(settings: CursorSettings(defaults: defaults), see: nil)
            cursors.untouched = { 0 }
            cursors.know([actor], connected: [])
            let bounds = CGRect(x: 0, y: 0, width: 1600, height: 1000)
            cursors.saw(CursorDesk(screens: [.init(bounds: bounds, free: bounds)],
                windows: [.init(id: 1, pid: 10, owner: "Chat", frame: CGRect(x: 100, y: 100, width: 900, height: 700))], controls: []), now: 1000)
            if work.isDone {
                cursors.hear([AIAtWork(id: "chat", say: "Editing", windows: ["Chat"])], now: 999)
                cursors.step(pointer: CGPoint(x: 20, y: 980), now: 999)
            }
            cursors.hear([work], now: 1000)
            for i in 1...30 { cursors.step(pointer: CGPoint(x: 20, y: 980), now: 1000 + Double(i) / 60) }
            let cursor = try #require(cursors.shown.first)
            #expect(cursor.status == ActiveActors.status(for: actor))
            #expect(cursor.displayedWord == ai.title)
            try await draw("ai-cursor--\(word)", .none, size: CGSize(width: 360, height: 140)) {
                LiveCursorFigure(cursor: cursor, chosen: true)
                    .environment(\.motionMoment, 1000)
                    .position(x: cursor.onLeft ? 320 : 40, y: 48)
                    .background(Color(nsColor: .underPageBackgroundColor))
            }
        }
    }

    @Test func cardsOfAIs() async throws {
        let quiet = Self.mina, busy = Self.theo
        try await draw("actor-hover-card") { ActorHoverGlanceCard(actor: busy, connectedNames: ["Theo"], installedHarnesses: OpenInHoverTests.harnesses) }
        try await draw("actor-hover-card--quiet") { ActorHoverGlanceCard(actor: quiet, connectedNames: ["Mina"]) }
        try await draw("actor-hover-card--window") { ActorHoverGlanceCard(actor: busy, connectedNames: ["Theo"], thumbnail: PretendMac.picture("Build"), windowAppName: "Terminal", windowTitle: "Release build") }
        try await draw("actor-hover-card--writing") { ActorHoverGlanceCard(actor: busy, connectedNames: ["Theo"], messageExpanded: .constant(true), onSendMessage: { _, _ in true }) }
        try await draw("actor-hover-card--sound") { ActorHoverGlanceCard(actor: busy, connectedNames: ["Theo"], audioMixerExpanded: .constant(true), onToggleMute: { _ in }) }
        try await draw("actor-hover-card--face") { ActorHoverGlanceCard(actor: busy, connectedNames: ["Theo"], characterExpanded: .constant(true)) }

        // Canonical Option B host-computer + screen-truth states (fixture-only, zero real user data):
        // (1) Without a screen (resting on this Mac) — compact card, zero preview box, zero "Resting" noise.
        try await draw("actor-hover-card--without-screen") {
            ActorHoverGlanceCard(
                actor: quiet,
                connectedNames: ["Mina"],
                computerLabel: "on this Mac",
                computerSymbol: "laptopcomputer",
                hasOwnScreen: false,
                installedHarnesses: OpenInHoverTests.harnesses,
                onOpenIn: { _, _ in },
                onSendMessage: { _, _ in true },
                onToggleMute: { _ in },
                onLeave: { _ in },
                onRenameInline: { _, _ in },
                onViewSurface: { _ in }
            )
        }
        // (2) Without a screen (working on headless remote server, raw tool name translated to plain English).
        var serverWorker = Self.ai("Juno", "cursor", "Running update_steps", model: "claude-opus-5-6", harness: "cursor", title: "Release build")
        serverWorker.atWork = true
        try await draw("actor-hover-card--without-screen-working") {
            ActorHoverGlanceCard(
                actor: serverWorker,
                connectedNames: ["Juno"],
                computerLabel: "on Build 1",
                computerSymbol: "server.rack",
                hasOwnScreen: false,
                installedHarnesses: OpenInHoverTests.harnesses,
                onOpenIn: { _, _ in },
                onSendMessage: { _, _ in true },
                onToggleMute: { _ in },
                onLeave: { _ in },
                onRenameInline: { _, _ in },
                onViewSurface: { _ in }
            )
        }
        // (3) With own screen (remote Mac 2 / Studio Mac) — Option B header + crisp live preview with catchlight rim.
        try await draw("actor-hover-card--with-own-screen") {
            ActorHoverGlanceCard(
                actor: busy,
                connectedNames: ["Theo"],
                thumbnail: PretendMac.picture("Build"),
                windowAppName: "Studio Mac",
                computerLabel: "on Studio Mac",
                computerSymbol: "desktopcomputer",
                hasOwnScreen: true,
                installedHarnesses: OpenInHoverTests.harnesses,
                onOpenIn: { _, _ in },
                onSendMessage: { _, _ in true },
                onToggleMute: { _ in },
                onLeave: { _ in },
                onRenameInline: { _, _ in },
                onViewSurface: { _ in }
            )
        }

        let message = RoomMessageToastModel()
        message.current = RoomToastMessage(Self.ada, text: "The edit is cut. Do you want the long version or the one-minute version first?")
        message.isPresented = true
        func toast(_ model: RoomMessageToastModel) -> some View {
            RoomMessageToastView(model: model, onReply: { _ in }, onWriteTo: { _ in }, onQuiet: {}, onDismiss: {}, onHoverChanged: { _ in }).fixedSize()
        }
        try await draw("room-message-toast", .none) { toast(message).background(Color(nsColor: .underPageBackgroundColor)) }
        let words = "Listening, seeing, speaking, pointing and handing over are separate pieces, and any AI can take any of them. The fast one is just one way to put them together that somebody can pick, change or leave out."
        let long = RoomMessageToastModel()
        (long.current, long.isPresented) = (RoomToastMessage(Self.ada, text: words), true)
        try await draw("room-message-toast--long", .none) { toast(long).background(Color(nsColor: .underPageBackgroundColor)) }
        for (name, size) in [("", 1), ("--big", 1.6), ("--huge", 5)] {
            try await draw("ai-cursor-words\(name)", .none, size: CGSize(width: 60 + 300 * min(size, 3.2), height: 60 + 180 * size)) {
                CursorWithCard(pointer: CursorPointer(colour: Theme.Palette.canopy), card: CursorCard(name: "Ada", says: words, open: true, faceWidth: 0) { EmptyView() }, size: size)
                    .position(x: 20, y: 20)
                    .background(Color(nsColor: .underPageBackgroundColor))
            }
        }
        for (name, who) in [("one", [Self.mina]), ("many", Self.eight)] {
            let model = RoomMessageToastModel()
            for actor in who { model.arrivals.add(actor, isNew: true) }
            model.isPresented = true
            try await draw("room-message-toast--joined-\(name)", .none) { toast(model).background(Color(nsColor: .underPageBackgroundColor)) }
        }
    }

    @Test func onTheScreen() async throws {
        // What the companion shows at the foot of the screen, on something like a desktop.
        let desk = LinearGradient(colors: [Color(red: 0.55, green: 0.65, blue: 0.75), Color(red: 0.83, green: 0.78, blue: 0.7)], startPoint: .top, endPoint: .bottom)
        for (name, buddy, words) in [("listening", BuddyState.listening, "Find the invoice from"), ("paused", .paused, ""), ("thinking", .thinking, ""), ("working", .working, "Opening Mail"),
                                     ("error", .error, "The page didn't answer"), ("done", .done, "The edit is cut")] as [(String, BuddyState, String)] {
            let model = BuddyModel()
            model.set(state: buddy, text: words, actor: [.working, .thinking, .done, .error].contains(buddy) ? Self.ada : nil)
            if buddy == .listening { model.micLevel = 0.5 }
            try await draw("screen-overlay--\(name)", .none, size: CGSize(width: 560, height: 220)) {
                VStack(spacing: 8) {
                    if OverlayRootView.showsBuddyOrb(state: buddy, hasConfirm: model.confirm != nil) { BuddyView(state: buddy, micLevel: 0, micBands: [], time: 1, breath: 0, burst: nil) }
                    PillContent(model: model, time: BuddyModel.now)
                }
                .frame(width: 560, height: 220).background(desk)
            }
        }
        // Who hears you while drawing (pen out), and that nobody does while it is closed.
        for (name, who, words, isOpen) in [("one", [Self.ada], "Ada hears you", true), ("two", [Self.ada, Self.theo], "Ada and Theo hear you", true), ("many", Self.eight, "8 AIs hear you", true),
                                           ("nobody-chosen", [], "Say a name", true), ("nobody", [], "Nobody hears you", false)] as [(String, [ActorSeen], String, Bool)] {
            let model = BuddyModel()
            model.isPenOut = isOpen
            (model.hears, model.micLevel) = (BuddyModel.Hears(who: who.map(\.id), words: words, isOpen: isOpen), 0.5)
            try await draw("screen-overlay--hears-\(name)", .none, size: CGSize(width: 560, height: 220)) {
                PillContent(model: model, time: BuddyModel.now).frame(width: 560, height: 220).background(desk)
            }
        }
        let quote = "Can you find the train times?"
        for (name, sure, picked) in [
            ("sure", true, true), ("probably", false, true), ("kept-out", nil, true),
            ("kept-out-long", nil, true), ("kept-out-nobody", nil, false),
        ] as [(String, Bool?, Bool)] {
            let model = BuddyModel()
            model.isPenOut = true
            model.micLevel = 0.5
            model.hears = picked ? .init(who: [Self.ada.id], words: "Ada hears you") : .init(words: "Say a name")
            if let sure {
                let event = Envelope(type: EventType.liveTranscript, ts: 1, data: [
                    "role": "user", "text": .string(quote), "final": true,
                    "speaker": ["name": "Mira West", "sure": .bool(sure), "checked": true],
                ])
                let turn = try event.payload(LiveTranscript.self)
                model.spoken = .init(words: turn.text, speaker: turn.speaker, face: "human:mira")
            } else {
                let long = "Can you find the train times for tomorrow and see whether the last one home leaves before the concert ends or whether we can stay for the encore?"
                model.spoken = .init(keptOut: name == "kept-out-long" ? long : quote, from: picked ? Self.ada.name : nil)
            }
            try await draw("screen-overlay--hears-\(name)", .none, size: CGSize(width: 560, height: 220)) {
                PillContent(model: model, time: BuddyModel.now).frame(width: 560, height: 220).background(desk)
            }
        }
        for (name, happens) in [("asks", { $0.requestConfirm(id: "c1", summary: "Send \"See you at six\" to Rosa", countdown: 20, who: "Theo") }), ("error", { $0.showError("The speaker is gone") })] as [(String, (BuddyModel) -> Void)] {
            let model = BuddyModel()
            model.isPenOut = true
            (model.hears, model.micLevel) = (BuddyModel.Hears(who: [Self.ada.id], words: "Ada hears you"), 0.5)
            happens(model)
            model.advance(pointer: .zero)  // its clock runs
            let size = CGSize(width: 560, height: 220)
            try await draw("screen-overlay--hears-and-\(name)", .none, size: size) {
                OverlayRootView(model: model, displayID: model.hearsDisplay, origin: .zero, size: size).background(desk)
            }
            if name == "asks" {
                model.spoken = .init(keptOut: quote, from: Self.ada.name)
                model.cardDisplay = model.hearsDisplay
                try await draw("screen-overlay--hears-and-asks-kept-out", .none, size: size) {
                    OverlayRootView(model: model, displayID: model.hearsDisplay, origin: .zero, size: size).background(desk)
                }
            }
        }
        // Notices and multiple hearers on their own cursor cards, and "Nobody hears you" at the pill's place.
        do {
            let shotSize = CGSize(width: 640, height: 260)
            let bounds = CGRect(origin: .zero, size: shotSize)
            let shotSuite = "ai.xdive.pictures.on-cursor.\(UUID().uuidString)"
            let shotDefaults = try #require(UserDefaults(suiteName: shotSuite))
            defer { shotDefaults.removePersistentDomain(forName: shotSuite) }
            let shotScreen = CursorDesk.Screen(bounds: bounds, free: bounds)

            let drew = ActorSeen(id: "drew", name: "Drew", voice: nil, working_on: "Working", speaking: false, provider: "anthropic", on_call: true, lifecycle: "active", sessionId: "chat-drew", atWork: true)
            let noticeModel = BuddyModel(defaults: shotDefaults)
            noticeModel.visible = false
            let noticeCursors = LiveCursors(settings: CursorSettings(defaults: shotDefaults), see: nil)
            noticeCursors.untouched = { 0 }
            noticeCursors.know([drew], connected: [])
            noticeCursors.saw(CursorDesk(screens: [shotScreen], windows: [.init(id: 1, pid: 10, owner: "Editor", frame: bounds)]), now: 1000)
            noticeCursors.settings.change(CursorSettings.key(drew.lastingKey)) { $0.place = CGPoint(x: 90, y: 36) }
            noticeCursors.hear([AIAtWork(id: "chat-drew", state: "working", kind: "code", say: "Working", since_ms: Date().timeIntervalSince1970 * 1000, windows: ["Editor"])], now: 1000)
            let noticeOverlay = OverlayController(model: noticeModel, cursors: noticeCursors)
            noticeOverlay.opensWindows = false
            noticeModel.tell(
                "Drew picked AmphionLive 1.0 to talk with you live.",
                details: ["Drew picked AmphionLive 1.0 to talk with you live.", "Drew picked Pokka Mini to speak."],
                id: "voice",
                mark: "m1",
                by: drew.id,
                button: "Undo",
                close: "Keep"
            ) { _ in nil }
            for i in 1 ... 30 {
                noticeCursors.step(pointer: CGPoint(x: 10, y: 250), now: 1000 + Double(i) / 60)
                noticeOverlay.syncHearsPlace()
            }
            if let drewCursor = noticeCursors.shown.first {
                for isOpen in [false, true] {
                    drewCursor.noticeDetailsOpen = isOpen
                    try await draw("screen-overlay--on-the-cursor-notice-\(isOpen ? "open" : "closed")", .none, size: shotSize) {
                        OverlayRootView(model: noticeModel, cursors: noticeCursors, marks: noticeOverlay.marks, hand: noticeOverlay.hand,
                                        hoverGlanceState: noticeOverlay.actorHoverGlance.state, displayID: noticeModel.cardDisplay,
                                        origin: .zero, size: shotSize, visibleFrame: bounds).background(desk)
                    }
                }
            }

            var ada = Self.ada, theo = Self.theo
            ada.sessionId = "chat-ada"
            theo.sessionId = "chat-theo"
            let hearModel = BuddyModel(defaults: shotDefaults)
            hearModel.visible = false
            hearModel.audioMeter.update(level: 0.62, bands: [0.24, 0.48, 0.72, 0.90, 0.82, 0.64, 0.86, 0.78, 0.56, 0.42, 0.30, 0.20])
            let hearCursors = LiveCursors(settings: CursorSettings(defaults: shotDefaults), see: nil)
            hearCursors.untouched = { 0 }
            hearCursors.know([ada, theo], connected: [])
            hearCursors.saw(CursorDesk(screens: [shotScreen], windows: [.init(id: 1, pid: 10, owner: "Editor", frame: bounds)]), now: 1000)
            hearCursors.settings.change(CursorSettings.key(ada.lastingKey)) { $0.place = CGPoint(x: 64, y: 44) }
            hearCursors.settings.change(CursorSettings.key(theo.lastingKey)) { $0.place = CGPoint(x: 64, y: 136) }
            hearCursors.hear = [ada.id, theo.id]
            hearCursors.hear([
                AIAtWork(id: "chat-ada", state: "working", kind: "code", say: "Editing", since_ms: Date().timeIntervalSince1970 * 1000, windows: ["Editor"]),
                AIAtWork(id: "chat-theo", state: "working", kind: "test", say: "Testing", since_ms: Date().timeIntervalSince1970 * 1000, windows: ["Editor"]),
            ], now: 1000)
            let hearOverlay = OverlayController(model: hearModel, cursors: hearCursors)
            hearOverlay.opensWindows = false
            hearModel.hears = .init(who: [ada.id, theo.id], words: "Ada and Theo hear you")
            for i in 1 ... 30 {
                hearCursors.step(pointer: CGPoint(x: 10, y: 250), now: 1000 + Double(i) / 60)
                hearOverlay.syncHearsPlace()
            }
            try await draw("screen-overlay--on-the-cursor-two-hearers", .none, size: shotSize) {
                OverlayRootView(model: hearModel, cursors: hearCursors, marks: hearOverlay.marks, hand: hearOverlay.hand,
                                hoverGlanceState: hearOverlay.actorHoverGlance.state, displayID: hearModel.hearsDisplay,
                                origin: .zero, size: shotSize, visibleFrame: bounds).background(desk)
            }

            let nobodyModel = BuddyModel(defaults: shotDefaults)
            nobodyModel.visible = false
            nobodyModel.hears = .init(words: "Nobody hears you", isOpen: false)
            try await draw("screen-overlay--on-the-cursor-nobody-hears", .none, size: shotSize) {
                OverlayRootView(model: nobodyModel, displayID: nobodyModel.hearsDisplay, origin: .zero, size: shotSize, visibleFrame: bounds).background(desk)
            }
        }
        // The two cards that wait for the person's press, above the pill.
        let asks = BuddyModel(), tells = BuddyModel()
        asks.confirm = BuddyModel.Confirm(id: "send", summary: "Press \"Send\" in Mail", total: 20, start: BuddyModel.now - 7, who: "Claude Code")
        tells.tell("Your AIs can't click or type right now.", button: "Let them") {}
        let mail = BuddyModel(), purchase = BuddyModel(), deletion = BuddyModel(), command = BuddyModel()
        command.requestConfirm(id: "command", summary: "List the files.\nls -lt | head", countdown: 20, who: "Theo")
        mail.requestConfirm(id: "mail", summary: "Press \"Send\" in Mail\nTo: ana@example.com\nFirst line: The edit is ready.", countdown: 20, who: "Claude Code")
        purchase.requestConfirm(id: "pay", summary: "Press \"Buy\"\nTotal: $15\nShop: Books", countdown: 20, who: "Ada")
        deletion.requestConfirm(id: "delete", summary: "Press \"Delete\"\nItem: Notes.txt", countdown: 20, who: "Theo")
        for (name, model) in [("waiting", asks), ("unknown", asks), ("mail", mail), ("purchase", purchase), ("delete", deletion), ("command", command), ("notice", tells)] {
            try await draw("screen-overlay--\(name)", .none, size: CGSize(width: 560, height: 220)) {
                Group {
                    if let c = model.confirm { ConfirmPill(c, remaining: 13, onApprove: { _ in }, onCancel: {}) }
                    if let notice = model.notice { NoticePill(notice: notice) { _ in } }
                }
                .frame(width: 560, height: 220).background(desk)
            }
        }
        let voices = BuddyModel()
        voices.tell("Drew and Priya changed how you and your AIs talk.", details: ["Drew picked AmphionLive 1.0 to talk with you live.", "Drew picked Pokka Mini to speak.", "Priya picked LFM3-VL-2B to answer you."],
                    button: "Undo", close: "Keep") { _ in nil }
        let changed = try #require(voices.notice)
        for isOpen in [false, true] {
            try await draw("screen-overlay--voices-\(isOpen ? "open" : "closed")", .none, size: CGSize(width: 640, height: 220)) {
                NoticePill(notice: changed, isOpen: isOpen) { _ in }.frame(width: 640, height: 220).background(desk)
            }
        }
        var juno = Self.ai("Juno", "cursor", "Running update_steps", model: "claude-opus-5-6", harness: "cursor", title: "Refine wall layout")
        juno.atWork = true
        var kai = Self.ai("Kai", "openai", nil, model: "gpt-6-luna", harness: "codex", title: "Release checklist")
        kai.question = "Ship this build now?"
        let people = [Self.ada, Self.theo, Self.mina, juno, kai]
        let mac = PretendMac()
        let viewed = try state(people)
        viewed.pendingDecisions = [
            CoordinatorDecisionItem(id: "d-wall", title: "Ship this build now?", summary: "All checks passed.", madeBy: kai.id, actorName: "Kai", choices: [.init(id: "yes", label: "Ship", kind: "choose")])
        ]
        let viewer = SurfaceViewerController(appState: viewed, surfaceHub: ActorSurfaceStreamHub(desktops: AIDesktops.pretend(mac), captureBackend: mac))
        defer { viewer.stop() }
        try await draw("surface-viewer--nobody", size: CGSize(width: 980, height: 620)) { SurfaceViewerView(state: viewed, controller: viewer) }
        let first = viewer.newDesktop(name: "Inbox", owner: people[0])
        viewer.newDesktop(name: "Build runner", owner: people[1])
        for _ in 0..<400 where viewer.desktops.count < 2 || !viewer.desktops.allSatisfy({ $0.state == .live }) { try await Task.sleep(for: .milliseconds(5)) }
        viewer.open(actors: people)
        for _ in 0..<200 where viewer.frames.count < 2 { try await Task.sleep(for: .milliseconds(5)) }
        try await draw("surface-viewer", size: CGSize(width: 980, height: 620), turns: 14) { SurfaceViewerView(state: viewed, controller: viewer) }
        try await draw("surface-viewer--palette-wall", size: CGSize(width: 980, height: 620), turns: 14) {
            SurfaceViewerView(state: viewed, controller: viewer, previewPaletteOpen: true)
        }
        try await draw("surface-viewer--house", size: CGSize(width: 980, height: 620), turns: 14) {
            SurfaceViewerView(state: viewed, controller: viewer)
                .environment(\.popoverLookOverride, PopoverLookStore.houseID)
        }
        viewer.makingNew = true
        try await draw("surface-viewer--new-desktop", size: CGSize(width: 980, height: 620), turns: 14) { SurfaceViewerView(state: viewed, controller: viewer) }
        viewer.makingNew = false

        // Fixture scenes for Computer View calm rail, active Draw capsule dock + clamped author pill, and persisted Wall thumbnail strokes.
        do {
            var studioKai = Self.ai("Kai", "openai", "Running tests", model: "gpt-6-luna", harness: "codex", title: "Release checklist")
            studioKai.sessionId = "Kai"
            studioKai.atWork = true
            var studioMina = Self.ai("Mina", "gemini", nil, model: "gemini-4-pro", harness: "t3-code", title: "Review notes")
            studioMina.sessionId = "Mina"
            let studioPeople = [studioKai, studioMina]
            let studioState = try state(studioPeople)
            let answerScript = """
                while read -r q; do
                    echo '{"busy":30,"jobs":[{"what":"job.sh","chat":"Kai","lines":["FAIL frame 67","/var/tmp/runner/frame_67.log","exit 1"],"seconds":420},{"what":"sync.sh","chat":"Mina","lines":["waiting"],"seconds":90}],"programs":[{"name":"Xcode","share":24,"seconds":300},{"name":"Safari","share":6,"seconds":90}],"ready":["small"],"picture":0}'
                done
                """
            let studioMacEntry = OwnComputer(name: "Studio Mac", ssh: ["/bin/sh", "-c", answerScript], screen: true)
            let studioComputers = OwnComputers([studioMacEntry], script: "")
            studioComputers.look(.wall(seen: ["Studio Mac"]))
            for _ in 0..<400 where studioComputers.all.first?.state != .answers { try await Task.sleep(for: .milliseconds(5)) }
            studioComputers.look(.nobody)
            studioComputers.all[0].last?.picture = PretendMac.picture("Build")
            let studioMac = PretendMac()
            let studioViewer = SurfaceViewerController(
                appState: studioState,
                surfaceHub: ActorSurfaceStreamHub(desktops: AIDesktops.pretend(studioMac), computers: studioComputers, captureBackend: studioMac)
            )
            defer { studioViewer.stop() }
            studioViewer.order = .computers
            let studioSpot = try #require(studioViewer.wall().screens.first)

            // (a) Computer View default collapsed rail + Control / Draw / Talk / ... action dock (Standard + House).
            studioViewer.open(studioSpot)
            try await draw("surface-viewer--computer", size: CGSize(width: 980, height: 620), turns: 14) {
                SurfaceViewerView(state: studioState, controller: studioViewer)
            }
            try await draw("surface-viewer--computer--house", size: CGSize(width: 980, height: 620), turns: 14) {
                SurfaceViewerView(state: studioState, controller: studioViewer)
                    .environment(\.popoverLookOverride, PopoverLookStore.houseID)
            }

            // (a2) Active Control state: Hand back primary CTA + calm Cobalt 1.5pt rim + bottom cue pill (Standard + House).
            try await draw("surface-viewer--control-active", size: CGSize(width: 980, height: 620), turns: 14) {
                SurfaceViewerView(state: studioState, controller: studioViewer, initialControlling: true)
            }
            try await draw("surface-viewer--control-active--house", size: CGSize(width: 980, height: 620), turns: 14) {
                SurfaceViewerView(state: studioState, controller: studioViewer, initialControlling: true)
                    .environment(\.popoverLookOverride, PopoverLookStore.houseID)
            }

            // (a3) Friend's shared screen dock: Request control · Draw · Knock inline (Standard + House).
            studioViewer.surfaceHub.shared = [
                SharedScreen(id: "sam/screen", name: "Sam", computer: "Sam's Mac", controlState: "requestable") {
                    let view = NSImageView(image: NSImage(cgImage: PretendMac.picture("Notes"), size: .zero))
                    view.imageScaling = .scaleProportionallyUpOrDown
                    return view
                }
            ]
            studioViewer.order = .everyone
            for _ in 0..<100 where studioViewer.shared.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
            if let friendSpot = studioViewer.wall().screens.first(where: { $0.tile.shared != nil }) {
                studioViewer.open(friendSpot)
                try await draw("surface-viewer--friend-shared", size: CGSize(width: 980, height: 620), turns: 14) {
                    SurfaceViewerView(state: studioState, controller: studioViewer)
                }
                try await draw("surface-viewer--friend-shared--house", size: CGSize(width: 980, height: 620), turns: 14) {
                    SurfaceViewerView(state: studioState, controller: studioViewer)
                        .environment(\.popoverLookOverride, PopoverLookStore.houseID)
                }
            }

            // (a4) Guest pending `Requested…` dock state (cobalt dot, click to cancel) (Standard + House).
            studioViewer.surfaceHub.shared = [
                SharedScreen(id: "sam/screen", name: "Sam", computer: "Sam's Mac", controlState: "requested") {
                    let view = NSImageView(image: NSImage(cgImage: PretendMac.picture("Notes"), size: .zero))
                    view.imageScaling = .scaleProportionallyUpOrDown
                    return view
                }
            ]
            for _ in 0..<50 where studioViewer.shared.first?.controlState != "requested" { try await Task.sleep(for: .milliseconds(5)) }
            if let reqSpot = studioViewer.wall().screens.first(where: { $0.tile.shared != nil }) {
                studioViewer.open(reqSpot)
                try await draw("surface-viewer--friend-requested", size: CGSize(width: 980, height: 620), turns: 14) {
                    SurfaceViewerView(state: studioState, controller: studioViewer)
                }
                try await draw("surface-viewer--friend-requested--house", size: CGSize(width: 980, height: 620), turns: 14) {
                    SurfaceViewerView(state: studioState, controller: studioViewer)
                        .environment(\.popoverLookOverride, PopoverLookStore.houseID)
                }
            }
            studioViewer.surfaceHub.shared = []
            studioViewer.order = .computers
            studioViewer.open(studioSpot)

            // (a5) Host incoming ControlRequestCard (known friend + 30s stranger cooldown) & active guest-control top pill.
            let fixedClock = Date(timeIntervalSince1970: 1_767_000_000)
            let knownRequest = HostControlRequest(
                roomID: "room-demo",
                actorID: "actor:sam",
                displayName: "Sam",
                peerKey: "key-sam",
                surfaceID: "surf-main",
                requestedAt: fixedClock,
                isStranger: false
            )
            let strangerRequest = HostControlRequest(
                roomID: "room-demo",
                actorID: "actor:devon",
                displayName: "Devon",
                peerKey: "key-devon",
                surfaceID: "surf-main",
                requestedAt: fixedClock.addingTimeInterval(-6),
                isStranger: true
            )
            let activeSam = ActiveGuestController(
                roomID: "room-demo",
                actorID: "actor:sam",
                displayName: "Sam",
                surfaceID: "surf-main",
                expiresAt: fixedClock.addingTimeInterval(900),
                stopGeneration: 1
            )
            try await draw("surface-viewer--host-request-known", size: CGSize(width: 980, height: 620), turns: 14) {
                SurfaceViewerView(state: studioState, controller: studioViewer, previewControlRequest: knownRequest, previewNow: fixedClock)
            }
            try await draw("surface-viewer--host-request-stranger", size: CGSize(width: 980, height: 620), turns: 14) {
                SurfaceViewerView(state: studioState, controller: studioViewer, previewControlRequest: strangerRequest, previewNow: fixedClock)
            }
            try await draw("surface-viewer--host-request-stranger--house", size: CGSize(width: 980, height: 620), turns: 14) {
                SurfaceViewerView(state: studioState, controller: studioViewer, previewControlRequest: strangerRequest, previewNow: fixedClock)
                    .environment(\.popoverLookOverride, PopoverLookStore.houseID)
            }
            try await draw("surface-viewer--host-active-control", size: CGSize(width: 980, height: 620), turns: 14) {
                SurfaceViewerView(state: studioState, controller: studioViewer, previewActiveController: activeSam, previewNow: fixedClock)
            }
            try await draw("surface-viewer--host-active-control--house", size: CGSize(width: 980, height: 620), turns: 14) {
                SurfaceViewerView(state: studioState, controller: studioViewer, previewActiveController: activeSam, previewNow: fixedClock)
                    .environment(\.popoverLookOverride, PopoverLookStore.houseID)
            }

            // (a6) Wave 3 contextual `⌘K` SurfaceCommandPalette (main list + in-place sub-views: Search screen memory & Spoken words).
            try await draw("surface-viewer--palette", size: CGSize(width: 980, height: 620), turns: 14) {
                SurfaceViewerView(state: studioState, controller: studioViewer, previewPaletteOpen: true)
            }
            try await draw("surface-viewer--palette--house", size: CGSize(width: 980, height: 620), turns: 14) {
                SurfaceViewerView(state: studioState, controller: studioViewer, previewPaletteOpen: true)
                    .environment(\.popoverLookOverride, PopoverLookStore.houseID)
            }
            try await draw("surface-viewer--palette-memory", size: CGSize(width: 980, height: 620), turns: 14) {
                SurfaceViewerView(state: studioState, controller: studioViewer, previewPaletteOpen: true, previewPaletteSubViewID: "search_memory")
            }
            try await draw("surface-viewer--palette-words", size: CGSize(width: 980, height: 620), turns: 14) {
                SurfaceViewerView(state: studioState, controller: studioViewer, previewPaletteOpen: true, previewPaletteSubViewID: "spoken_words")
            }

            // (b) Active Draw capsule dock with strokes + whisper-quiet clamped author pill ("Sam").
            let pinnedHiStrokes: [SurfaceDrawingStroke] = [
                // Near top-left corner to prove >= 8pt clamping of the author pill.
                SurfaceDrawingStroke(
                    colorHex: "#FFC629", lineWidth: 3.5,
                    points: [CGPoint(x: 0.03, y: 0.04), CGPoint(x: 0.03, y: 0.16)],
                    authorID: "person:sam", authorName: "Sam"
                ),
                SurfaceDrawingStroke(
                    colorHex: "#FFC629", lineWidth: 3.5,
                    points: [CGPoint(x: 0.03, y: 0.10), CGPoint(x: 0.09, y: 0.10)],
                    authorID: "person:sam", authorName: "Sam"
                ),
                SurfaceDrawingStroke(
                    colorHex: "#FFC629", lineWidth: 3.5,
                    points: [CGPoint(x: 0.09, y: 0.04), CGPoint(x: 0.09, y: 0.16)],
                    authorID: "person:sam", authorName: "Sam"
                ),
                SurfaceDrawingStroke(
                    colorHex: "#FFC629", lineWidth: 3.5,
                    points: [CGPoint(x: 0.13, y: 0.08), CGPoint(x: 0.13, y: 0.16)],
                    authorID: "person:sam", authorName: "Sam"
                ),
            ]
            studioViewer.pinDrawing(for: studioSpot.tile, strokes: pinnedHiStrokes, authorID: "person:sam", authorName: "Sam")

            let activeDraftStrokes: [SurfaceDrawingStroke] = [
                SurfaceDrawingStroke(
                    colorHex: "#E04A3A", lineWidth: 3.5,
                    points: [CGPoint(x: 0.36, y: 0.34), CGPoint(x: 0.48, y: 0.31), CGPoint(x: 0.62, y: 0.36), CGPoint(x: 0.60, y: 0.56), CGPoint(x: 0.38, y: 0.57), CGPoint(x: 0.36, y: 0.34)],
                    authorID: "actor:local", authorName: "You"
                )
            ]
            try await draw("surface-viewer--draw-active", size: CGSize(width: 980, height: 620), turns: 14) {
                SurfaceViewerView(state: studioState, controller: studioViewer, initialDrawing: true, initialDraftStrokes: activeDraftStrokes)
            }
            try await draw("surface-viewer--draw-active--house", size: CGSize(width: 980, height: 620), turns: 14) {
                SurfaceViewerView(state: studioState, controller: studioViewer, initialDrawing: true, initialDraftStrokes: activeDraftStrokes)
                    .environment(\.popoverLookOverride, PopoverLookStore.houseID)
            }

            // (c) Persisted strokes on the Wall thumbnail (clean strokes ONLY, zero tiny author pills).
            studioViewer.pinDrawing(for: studioSpot.tile, strokes: activeDraftStrokes, authorID: "actor:local", authorName: "You")
            studioViewer.showWall()
            try await draw("surface-viewer--wall-pinned", size: CGSize(width: 980, height: 620), turns: 14) {
                SurfaceViewerView(state: studioState, controller: studioViewer)
            }
            try await draw("surface-viewer--wall-pinned--house", size: CGSize(width: 980, height: 620), turns: 14) {
                SurfaceViewerView(state: studioState, controller: studioViewer)
                    .environment(\.popoverLookOverride, PopoverLookStore.houseID)
            }
        }

        viewer.landing = .desktop(first)
        let layout = ShelfLayout(count: viewer.takers().count, screenWidth: 1728)
        try await draw("hand-over-shelf", .none) { HandOverShelfView(controller: viewer, layout: layout).padding(24) }

        let day = StepBackRoomTests.Day(["Nova", "Kai"])
        await day.open(["Nova", "Kai"])
        day.step.open()
        await day.until("you are in the room") { day.room }
        try await draw("step-back", .none, size: CGSize(width: 1728, height: 1117), turns: 10) { RoomView(day.step) }
        day.step.goHome()
        let alone = StepBackRoomTests.Day([])
        alone.step.addAnAI = {}
        alone.step.open()
        await alone.until("you are in the room") { alone.room }
        try await draw("step-back--alone", .none, size: CGSize(width: 1728, height: 1117), turns: 10) { RoomView(alone.step) }
        alone.step.goHome()

        try await draw("gifs-and-stickers--offline") { StickerGifMemePickerView(serviceBaseURL: "http://127.0.0.1:9", onSelectSticker: { _ in }, onSelectRemoteMedia: { _ in }).frame(width: 360).padding(16) }
        try await draw("membership-card") { MembershipCardSheet(model: .previewSample(), isStatic: true) }
    }

    // MARK: The three cursors with a face

    /// Where they are in the first minute: the ring at three moments, the person's press, on the way to the steps, two steps, the end, and
    /// the round button at its real size and four times as large in each state. Drawn as a Retina screen shows them, without a window.
    @Test func theThreeCursors() throws {
        guard Self.folder != nil, "faces--".hasPrefix(Self.only) || Self.only.hasPrefix("faces--") else { return }
        let size = CGSize(width: 1470, height: 956)
        let orbStates: [(XDiveOrbState, Double)] = [
            (.idle, 0.0),
            (.listening, 0.48),
            (.speaking, 0.80),
            (.thinking, 0.28),
            (.confirming, 0.36),
        ]
        for dark in [false, true] {
            let side = dark ? "dark" : "light"
            for (name, time) in [("ring-falls", 6.6), ("ring-before-a-click", 8.45), ("ring-turns", 12.6), ("to-the-steps", 22.7), ("press", 60.35)] {
                try write(NSBitmapImageRep(cgImage: try #require(SampleFirstMinute.film(at: time, on: size, isDark: dark, scale: 2), "\(name)")), "faces--\(name)--\(side)")
            }
            for card in ["hands", "voice", "bye"] {
                try write(NSBitmapImageRep(cgImage: try #require(SampleFirstMinute.picture(showing: card, on: size, isDark: dark, scale: 2), "\(card)")), "faces--step-\(card)--\(side)")
            }
            let look: XdiveLookTokens = dark ? .obsidian : .warmPaper
            for (sizeName, diameter) in [("orb", 60.0), ("orb-4x", 240.0)] {
                for (state, level) in orbStates {
                    let orb = XDiveOrbView(state: state, voiceLevel: level, diameter: diameter)
                        .padding(diameter * 0.2)
                        .background(look.backgroundColor)
                        .xdiveLook(look)
                        .environment(\.colorScheme, dark ? .dark : .light)
                    let painter = ImageRenderer(content: orb)
                    painter.scale = 2
                    try write(NSBitmapImageRep(cgImage: try #require(painter.cgImage, "\(sizeName)-\(state.rawValue)")), "faces--\(sizeName)-\(state.rawValue)--\(side)")
                }
            }
        }
    }

    // MARK: Windows and questions

    @Test func windows() async throws {
        // As a person sees them: over a desktop, in the light of the stage.
        let minute: FirstMinuteLook = MacLook.current.rows()
        for id in (Array(minute.cards.keys) + ["hello-left-out"]).sorted() where minute.cards[id]?.title != "" && Self.folder != nil && "first-minute--\(id)".hasPrefix(Self.only) {
            for dark in [false, true] {
                let picture = try #require(SampleFirstMinute.picture(showing: id, on: CGSize(width: 1470, height: 956), isDark: dark, scale: id.hasPrefix("hello") ? 2 : 1), "\(id)")
                try write(NSBitmapImageRep(cgImage: picture), "first-minute--\(id)--\(dark ? "dark" : "light")")
            }
        }
        func ask(_ name: String, _ words: BigQuestionWords, field: String? = nil, text: String = "") async throws {
            try await draw(name, .none) {
                BigQuestion(words, field: field.map { BigQuestionField($0, text: .constant(text)) }, isStill: true) { _ in }
                    thing: { if field == nil { BigQuestionThing.icon(XdiveBrandMark.image()) } else { BigQuestionThing.face("Ada") } } choice: { EmptyView() }
            }
        }
        try await ask("question--name", BigQuestionWords("What do you want to call Ada?", press: "Save", later: "Cancel"), field: "A name", text: "Ada")
        try await ask("question--role", BigQuestionWords("What does Ada do in this room?", press: "Save", later: "Cancel"), field: "Referee, reviewer, scribe")
        try await ask("question--update", UpdateController.newVersion)
        for (how, agreed, app) in [("", nil, ""), ("--somebody-new", ["OpenAI"], ""), ("--one-app", nil, "Safari")] as [(String, Set<String>?, String)] {
            let asks = try self.state()
            asks.consent = Disclosure.Consent(accepted: agreed)
            asks.brainGoesTo = agreed == nil ? [:] : ["words": "Anthropic"]
            let question = AskToSee(state: asks)
            if !app.isEmpty { (question.capture, question.app) = (.app, app) }
            try await draw("ask-to-see\(how)", .none) { AskToSeeView(question: question, state: asks, isStill: true) }
        }
    }

    // MARK: Settings

    @Test func settings() async throws {
        let answers = Self.service
        for (state, service) in [("", try MadeUpService { answers($0.line) }), ("--offline", nil)] as [(String, MadeUpService?)] {
            setenv("XDIVE_SCREEN_LAYER_URL", (service?.url.absoluteString ?? "http://127.0.0.1:9") + "/", 1)
            for pane in SettingsView.Pane.allCases {
                let app = try self.state(service == nil ? [] : Self.eight)
                if service != nil {
                    app.tasks = [Self.task("Search for Jev", Self.steps.prefix(3) + [], state: "done", began: -600, ended: -591), Self.task("Rename the Q4 deck in Finder", [], state: "done", began: -7200, ended: -7186),
                                 Self.task("Book Thursday 3 pm with Sam", [], state: "stopped", began: -90000, ended: -89991)]
                } else {
                    app.status = .unreachable(AppState.noService)
                }
                app.speech.tool = { _ in ("/bin/echo", ["parakeet:v3:hearing 0"]) }
                let name = String(pane.address.dropFirst("screen:xdive/".count))
                try await draw("\(name)\(state)", .none, size: CGSize(width: 820, height: 1500), turns: 20, still: false) {
                    SettingsView(state: app, navigation: SettingsNavigationState(selectedPane: pane))
                }
                if ProcessInfo.processInfo.environment["XDIVE_SHOTS_QUESTIONS"] != nil { print("ASKED", name, Set(service?.questions.map(\.line) ?? []).sorted()) }
            }
        }
        let updated = try MadeUpService { $0.line.hasSuffix("thinks-with") ? (200, Zz.afterAnUpdate) : answers($0.line) }
        setenv("XDIVE_SCREEN_LAYER_URL", updated.url.absoluteString + "/", 1)
        let hadPicked = try state()
        hadPicked.defaults.set("Anthropic", forKey: "provider")
        try await draw("pane-models--after-an-update", .none, size: CGSize(width: 820, height: 1500), turns: 20, still: false) {
            SettingsView(state: hadPicked, navigation: SettingsNavigationState(selectedPane: .models))
        }
        setenv("XDIVE_SCREEN_LAYER_URL", "http://127.0.0.1:9/", 1)
        let closed = try state()
        closed.consent = Disclosure.Consent()
        try await draw("pane-privacy--nobody-sees", .none, size: CGSize(width: 820, height: 1500), turns: 20, still: false) {
            SettingsView(state: closed, navigation: SettingsNavigationState(selectedPane: .privacy))
        }

        let trouble = VoiceStackTests.answer(why: "Studio Mac can't be reached. Nobody hears you until you pick somebody else.", kokoroLacks: "Isn't running", isHere: false)
        for (name, answer, coming, isAdding) in [
            ("trouble", trouble, nil, false), ("downloading", VoiceStackTests.answer(isHere: false), .init(group: "parakeet:v3:hearing", part: 0.42), false), ("own-server", VoiceStackTests.answer(), nil, true),
        ] as [(String, String, SpeechModels.Coming?, Bool)] {
            let service = try MadeUpService { _ in (200, answer) }
            let app = try self.state(), store = VoiceStackStore(serviceBaseURL: service.url), models = SpeechModels(coming: coming)
            models.tool = { _ in ("/usr/bin/true", []) }
            try await draw("pane-voice--\(name)", .none, size: CGSize(width: 620, height: 1100), turns: 20, still: false) {
                SettingsVoicePane(state: app, capabilities: CapabilitiesSettingsStore(), store: store, models: models, navigation: SettingsNavigationState(selectedPane: .voice), isAdding: isAdding)
            }
        }
        let voiceChange = #"{"mark":"m1","by":"Drew","parts":["live","speaks"],"places":{"live":"on this Mac","speaks":"on this Mac"},"text":"Drew picked AmphionLive 1.0 to talk with you live.","details":["Drew picked AmphionLive 1.0 to talk with you live.","Drew picked Pokka Mini to speak."]}"#
        let voiceChangeAnswer = VoiceStackTests.answer(changedByOther: voiceChange)
        let voiceChangeService = try MadeUpService { _ in (200, voiceChangeAnswer) }
        let voiceChangeApp = try self.state()
        let voiceChangeStore = VoiceStackStore(serviceBaseURL: voiceChangeService.url)
        let voiceChangeModels = SpeechModels()
        voiceChangeModels.tool = { _ in ("/usr/bin/true", []) }
        voiceChangeApp.voiceStack.apply(try VoiceStackTests.snapshot(voiceChangeAnswer))
        try await draw("pane-voice--voice-change", .none, size: CGSize(width: 620, height: 1100), turns: 20, still: false) {
            SettingsVoicePane(state: voiceChangeApp, capabilities: CapabilitiesSettingsStore(), store: voiceChangeStore, models: voiceChangeModels, navigation: SettingsNavigationState(selectedPane: .voice))
        }

        for (name, kind) in [("voice-signature-sheet", ProfileSetupKind.voiceSignature), ("silent-speech-sheet", .silentSpeech), ("custom-gestures-sheet", .customGestures)] {
            try await draw(name) { kind.setupSheet(controller: .previewSample()) }
        }
        for available in [true, false] {
            let camera = CameraDeviceDescriptor(uniqueID: "fake", localizedName: "Camera", isBuiltIn: true)
            let bus = SharedCameraBus(config: .default, backend: MockFaceCameraBackend(devices: available ? [camera] : []))
            try await draw(available ? "face-recognition-sheet" : "face-recognition-sheet--no-camera") {
                FaceRecognitionSetupSheet(controller: .previewSample(), session: FaceCalibrationSession(busFactory: { bus }, canUseCamera: { _ in true }))
            }
        }
        for (name, phase) in [("recording", VoiceEnrollmentPhase.recording(elapsed: 4, progress: 0.4)), ("done", .enrolled(samplesCount: 1, matchScore: 0.97)), ("failed", .needsMicrophone), ("unplugged", .failed("xdive couldn’t open your microphone. Check that it’s connected."))] {
            func controller() -> ProfileSetupController {
                let controller = ProfileSetupController.previewSample()
                controller.enrollmentPhase = phase
                return controller
            }
            try await draw("voice-signature-sheet--\(name)") { VoiceSignatureEnrollmentSheet(controller: controller()) }
        }
        // The form for a trigger, once for each way to set something off.
        let triggers = ProfileTriggersStore(fileURL: FileManager.default.temporaryDirectory.appendingPathComponent("xdive-pictures-\(UUID().uuidString)/triggers.json"))
        let lesson = SoundLesson(ask: { _ in [:] }, listen: { _, _ in {} }, mayListen: { true })
        for (modality, sign, does) in [("voice_phrase", "good night", "listening.stop"), ("hand_gesture", "thumbs_up", "approve_pending"), ("hotkey", "ctrl+option+m", "audio.mute_all"), ("sound", "triple_clap", "control.emergency_stop")] {
            let row = ProfileTriggerBinding(label: "", modality: modality, match_key: sign, operation: does)
            try await draw("pane-profiles--trigger-\(modality)", .none, size: CGSize(width: 620, height: 420), turns: 20) {
                TriggerForm(store: triggers, lesson: lesson, taken: [], before: row, draft: row) { _ in }.padding(24)
            }
        }
        try await draw("pane-profiles--trigger-new-sound", .none, size: CGSize(width: 620, height: 420), turns: 20) {
            TriggerForm(store: triggers, lesson: lesson, taken: [], before: nil, draft: ProfileTriggerBinding(label: "", modality: "sound", match_key: "", operation: ""), teaches: true) { _ in }.padding(24)
        }
        let live = try state()
        live.surfaceShare = .previewSample()
        try await draw("pane-sharing--live", .none, size: CGSize(width: 820, height: 1500), turns: 20, still: false) {
            SettingsView(state: live, navigation: SettingsNavigationState(selectedPane: .sharing))
        }
        try await draw("keep-out-menu", .bubble) { KeepOutMenu(controller: live.surfaceShare) }
    }

    // MARK: The place for fun

    @Test func funPlace() async throws {
        let wasMuted = SoundFeedbackEngine.shared.player.panicMuted
        SoundFeedbackEngine.shared.player.panicMuted = true
        defer { SoundFeedbackEngine.shared.player.panicMuted = wasMuted }

        let momentsTable = Moments.rows["moments"] as? [String: [String: Any]] ?? [:]
        func packIDs(_ pack: String) -> [String] {
            guard let player = Moments.player,
                  let data = try? Data(contentsOf: player.appendingPathComponent("read-data/packs/\(pack).json")),
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let rows = json["rows"] as? [String: Any] else { return [] }
            let keys = rows.keys.sorted()
            if pack == "games", let idx = keys.firstIndex(of: "window-snake") {
                var reordered = keys
                reordered.remove(at: idx)
                reordered.insert("window-snake", at: 0)
                return reordered
            }
            return keys
        }
        let gameIDs = packIDs("games")
        let winIDs = packIDs("wins")
        func itemRow(_ id: String) -> [String: Any]? {
            guard var row = momentsTable[id] else { return nil }
            row["id"] = id
            return [
                "id": id,
                "name": row["name"] ?? id,
                "words": row["words"] ?? "",
                "value": row,
            ]
        }
        let groupsPayload: [[String: Any]] = [
            ["id": "wins", "name": "Wins", "home": false, "items": winIDs.compactMap(itemRow)],
            ["id": "games", "name": "Games", "home": false, "items": gameIDs.compactMap(itemRow)],
        ]

        func funState(people: [ActorSeen] = [Self.ada, Self.theo, Self.mina], open: Bool) throws -> AppState {
            let state = try state(people)
            state.controlSocketSend = { _, question, _ in
                if question["op"] as? String == "moments_find" {
                    return ["ok": true, "groups": groupsPayload]
                }
                return ["ok": true]
            }
            if open {
                state.moments.makerOpen = true
            }
            return state
        }

        func shot(_ name: String, _ state: AppState) async throws {
            try await draw(name, .none, turns: 12, waits: 0.35) {
                PopoverView(state: state, maximumHeight: 900, showArrow: true, isFloating: false, onToggleDock: {})
                    .padding(28).background(Color(nsColor: .underPageBackgroundColor))
            }
        }

        // 1. Closed/main panel with its Fun entry
        let closed = try funState(open: false)
        try await shot("fun-panel-closed", closed)

        // 2. Place for fun open (all 23 Games first, scrolling panel, Songs bar on top)
        let open = try funState(open: true)
        try await shot("fun-place-open", open)

        // 3. A song playing
        let songState = try funState(open: true)
        if let song = songState.moments.songs.songs.first(where: { $0.id == "arcade" }) ?? songState.moments.songs.songs.first {
            _ = songState.moments.songs.play(song)
        }
        defer { songState.moments.songs.stop() }
        try await shot("fun-song-playing", songState)

        // 4. A game running (Window snake)
        let runningState = try funState(open: true)
        if let snakeRow = momentsTable["window-snake"] {
            var full = snakeRow
            full["id"] = "window-snake"
            runningState.moments.maker.running = [MomentItem(moment: MomentValue(any: full))]
        }
        try await shot("fun-game-running", runningState)

        // 5. A game that needs a friend (Sea pong started while alone — actionable Invite / Play with an AI bar)
        let friendState = try funState(people: [], open: true)
        if let pongRow = momentsTable["sea-pong"] {
            var full = pongRow
            full["id"] = "sea-pong"
            let val = MomentValue(any: full)
            friendState.moments.maker.running = [MomentItem(moment: val)]
            friendState.moments.companyNeeded = "Sea pong"
        }
        try await shot("fun-game-needs-friend", friendState)
    }

    /// Ultra-minimal 1-row calm popover Brand Gate shots (idle collapsed, live tracking, unfolded Type tray) — Light + Dark.
    @Test func calmPopoverBarShots() async throws {
        let dp = DirectPlaneRuntime.shared
        func setFixtureCapabilities(hands: CapabilityTelemetryState, eyes: CapabilityTelemetryState, voice: CapabilityTelemetryState = .available) {
            dp.registerCapabilityProvider(id: "local.mac.senses-and-outputs") {
                [
                    CapabilityDescriptor(id: "cap:camera_hands:main", freedom: "expression", kind: "camera_hands", label: "Hands", symbol: "hand.raised.fill", tone: "cobalt", signalsOut: ["point", "pinch"], telemetryState: hands, activeSourceLabel: "MacBook Pro Camera", supportsBindingsInspector: true),
                    CapabilityDescriptor(id: "cap:camera_face_eyes:main", freedom: "expression", kind: "camera_face_eyes", label: "Eyes & face", symbol: "faceid", tone: "emerald", inactiveSymbolTone: "red", signalsOut: ["gaze", "blink"], telemetryState: eyes, activeSourceLabel: "MacBook Pro Camera", supportsBindingsInspector: true),
                    CapabilityDescriptor(id: "cap:mic_voice:main", freedom: "expression", kind: "mic_voice", label: "Voice", symbol: "waveform", tone: "emerald", signalsOut: ["utterance"], telemetryState: voice),
                    CapabilityDescriptor(id: "cap:silent_speech:main", freedom: "expression", kind: "silent_speech", label: "Silent", symbol: "mouth.fill", tone: "teal", signalsOut: ["utterance"], telemetryState: .available),
                    CapabilityDescriptor(id: "cap:audio_output:default", freedom: "perception", kind: "audio_output", label: "Speakers", symbol: "speaker.wave.2.fill", tone: "amber", signalsIn: ["audio_stream"], telemetryState: .enabled),
                ]
            }
        }

        // 1. Default collapsed 1-row calm bar (idle — zero header text, zero chatbox, zero Linda avatar, red Face ID when off)
        let idleState = try state([Self.ada, Self.theo, Self.mina])
        setFixtureCapabilities(hands: .available, eyes: .available)
        try await draw("calm-popover-default-idle", .none) {
            PopoverView(state: idleState, maximumHeight: 900, showArrow: true, isFloating: false, onToggleDock: {})
                .padding(28).background(Color(nsColor: .underPageBackgroundColor))
        }

        // 2. Active live tracking state (honest live green ONLY on tracking Hands, calm standby ink on Eyes)
        let trackingState = try state([Self.ada, Self.theo, Self.mina])
        setFixtureCapabilities(hands: .tracking, eyes: .enabled)
        try await draw("calm-popover-live-tracking", .none) {
            PopoverView(state: trackingState, maximumHeight: 900, showArrow: true, isFloating: false, onToggleDock: {})
                .padding(28).background(Color(nsColor: .underPageBackgroundColor))
        }

        // 3. Unfolded Type tray (full intact composer + compact recipient bar revealed ONLY on click of Typing icon)
        let typingState = try state([Self.ada, Self.theo, Self.mina])
        setFixtureCapabilities(hands: .available, eyes: .available)
        try await draw("calm-popover-type-unfolded", .none) {
            PopoverView(state: typingState, maximumHeight: 900, initialComposerOpen: true, showArrow: true, isFloating: false, onToggleDock: {})
                .padding(28).background(Color(nsColor: .underPageBackgroundColor))
        }
    }

    /// What the service would say, for the pages that ask it.
    nonisolated static func service(_ line: String) -> (Int, String) {
        if line.hasSuffix("app-notes") { return (200, #"{"ok":true,"apps":{"Mail":["Keep replies short."]},"enabled":true}"#) }
        if line.hasSuffix("thinks-with") { return (200, Zz.many) }
        if line.contains("voice-stack") { return (200, VoiceStackTests.answer(hears: "parakeet-tdt-0.6b-v3")) }
        return (404, "{}")
    }

    private enum Zz {
        static let many = """
        {"ok": true, "active": {"pick": "anthropic:claude-haiku-5-5", "name": "Claude Haiku 5.5", "company": "Anthropic"},
         "this_mac": {"name": "Gemma 4 E2B", "missing": null},
         "makers": [{"id": "ollama", "name": "Ollama", "company": null, "missing": null, "models": [{"id": "qwen3:8b", "name": "qwen3:8b"}]},
           {"id": "anthropic", "name": "Anthropic", "company": "Anthropic", "missing": null, "models": [{"id": "claude-opus-5-6", "name": "Claude Opus 5.6"}, {"id": "claude-haiku-5-5", "name": "Claude Haiku 5.5"}]}],
         "own": [{"id": "own-studio-mac", "label": "Studio Mac", "base_url": "http://192.168.1.20:8080/v1"}]}
        """
        /// Servers from an earlier version: one that can't be used, and one that was turned off.
        static let afterAnUpdate = """
        {"ok": true, "active": {"pick": null, "name": "Gemma 4 E2B", "company": null}, "this_mac": {"name": "Gemma 4 E2B", "missing": null},
         "makers": [{"id": "anthropic", "name": "Anthropic", "company": "Anthropic", "missing": null, "models": [{"id": "claude-haiku-5-5", "name": "Claude Haiku 5.5"}]}],
         "own": [{"id": "A", "label": "Studio Mac", "base_url": "https://studio.example.com/v1", "has_key": true, "why": null},
           {"id": "B", "label": "Garage server", "base_url": "http://garage.example.com/v1", "has_key": true, "why": "A key only goes to an address that starts with https."},
           {"id": "C", "label": "Old laptop", "base_url": "http://127.0.0.1:8080/v1", "why": null, "is_off": true}]}
        """
    }
}
