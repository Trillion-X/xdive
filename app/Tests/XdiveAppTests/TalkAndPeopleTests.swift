import AppKit
import ScreenLookMacChrome
import SwiftUI
import Testing
@testable import XdiveApp
@testable import XdiveClient
import XdiveCore

@MainActor @Suite(.serialized)
struct TalkAndPeopleTests {
    @Test func namesNeverBecomeAnImplicitBroadcast() throws {
        let linda = EveryScreenPictures.ai("Linda", "openai")
        let drew = EveryScreenPictures.ai("Drew", "claude", speaking: true)
        let state = try EveryScreenPictures().state([linda, drew])
        state.aiList.know([linda, drew])
        let menu = PopoverView(state: state)
        #expect(menu.conversation.ids == [drew.id])
        state.aiList.hears([AIList.key(of: linda)])
        #expect(menu.conversation.ids == [linda.id])
        #expect(menu.conversation.adding([drew.id, linda.id]) == [linda.id, drew.id])
        state.actors = [drew]
        #expect(menu.conversation.ids.isEmpty)
        #expect(state.aiList.ids(among: [drew]) == nil)
    }

    @Test func filesArriveAsBytesAndNeverFallBackToTheLocalPath() async throws {
        let state = try EveryScreenPictures().state()
        let linda = state.actors[0]
        let file = DropFile(name: "draft.txt", data: Data("one".utf8), mime: "text/plain")
        state.controlSocketSend = { _, request, _ in
            #expect(request["op"] as? String == "drop_send")
            #expect(request["to_actor_id"] as? String == linda.id)
            let item = LocketDropItem.from(dictionary: request.merging(["drop_id": "sample"]) { a, _ in a })
            #expect(item?.file == file)
            return ["ok": true]
        }
        #expect(await state.sendQuickDrop(to: linda, text: "", file: file))
        state.controlSocketSend = { _, request, _ in
            #expect(request["op"] as? String == "drop_send")
            return ["ok": false]
        }
        #expect(await !state.sendQuickDrop(to: linda, text: "Please read", file: file))
    }

    @Test func mentionsFollowEditsAndNeverSelectNamesakes() {
        let a = EveryScreenPictures.ai("Linda", "claude")
        var b = a
        b.id = "another"
        #expect(TeammatesSelection.resolveMentionedActorIDs(in: "@Linda", actors: [a, b]).isEmpty)
        #expect(TeammatesSelection.containsMention("Linda", in: "mail@Linda.example and @Linda, please"))
        #expect(!TeammatesSelection.containsMention("Linda", in: "mail@Linda.example and @Lindahl"))
    }

    @Test func aWallIsOnlyAProjection() async throws {
        let state = try EveryScreenPictures().state()
        let list = state.aiList, listener = UUID()
        let all = state.actors
        list.know(all)
        list.hears([AIList.key(of: all[0])])
        list.watch(listener, in: .room("main"), actors: all)
        defer { list.unwatch(listener) }
        var retired = all[1], resting = all[2]
        retired.name += " (retired)"
        resting.rests = true
        #expect(OrganizedActorsView.available([all[0], retired, resting]).map(\.id) == [all[0].id])
        #expect(OrganizedActorsView.available([all[0], retired, resting], resting: true).map(\.id) == [all[0].id, resting.id])
        #expect(list.ids(among: all) == [all[0].id])
    }

    @Test func cascadeKeepsAncestorsAndClosesOnlyTheChangedBranch() {
        let root = ScreenLookHoverPopoverGroup(coldDwellMs: 0)
        var level = root
        let screen = CGRect(x: -1280, y: 48, width: 1280, height: 680)
        var trigger = CGRect(x: -80, y: 690, width: 48, height: 24)
        for n in 0..<12 {
            let id = "row-\(n)"
            level.register(id: id, onPresent: {}, onDismiss: {})
            level.beginHover(id: id)
            #expect(level.activeID == id)
            let next = ScreenLookHoverPopoverPlacement.compute(bubbleSize: CGSize(width: 340, height: 490), triggerRect: trigger,
                                                               visibleFrame: screen, preferredArrowEdge: .trailing)
            #expect(screen.contains(next.frame))
            trigger = next.frame
            level = level.submenu
        }
        #expect(root.dismissDeepest())
        #expect(root.submenu.activeID == "row-1")
        root.submenu.register(id: "another", onPresent: {}, onDismiss: {})
        root.submenu.beginHover(id: "another")
        #expect(root.activeID == "row-0")
        #expect(root.submenu.activeID == "another")
        #expect(root.submenu.submenu.activeID == nil)
        root.dismissAll()
        #expect(root.submenu.activeID == nil)
    }

    /// A panel is measured on a copy of what is in it, again with every change. The copy goes away and leaves the real rows as they are.
    @Test func measuringAPanelLeavesItsRowsAsTheyAre() async throws {
        let state = try EveryScreenPictures().state(), stamp = Stamp()
        let group = ScreenLookHoverPopoverGroup(coldDwellMs: 0)
        group.ordersPanelFront = false
        var walls = 0
        state.onWallSign = { group, _ in
            group.register(id: SurfaceViewerWindowController.sign, onPresent: { walls += 1 }, onDismiss: {})
        }
        let window = hidden(PanelInAPanel(state: state, group: group, stamp: stamp), size: CGSize(width: 200, height: 100))
        defer { group.dismissAll(); window.close() }
        try await settle(window)
        // As the keyboard and a screen reader open them: no pointer comes over the row first.
        group.toggleClickPin(id: "outer")
        try await settle(window)
        group.submenu.toggleClickPin(id: "inner")
        try await settle(window)
        let isThere = { NSApp.windows.contains { $0 is ScreenLookHoverPopoverPanel && $0.frame.width > 700 } }
        #expect(group.submenu.activeID == "inner" && isThere())
        stamp.count += 1
        try await settle(window)
        #expect(group.activeID == "outer" && group.submenu.activeID == "inner", "What was open in it closed")
        group.submenu.beginHover(id: SurfaceViewerWindowController.sign)
        #expect(walls == 1)
    }

    private final class Stamp: ObservableObject { @Published var count = 0 }

    private struct PanelInAPanel: View {
        let state: AppState
        let group: ScreenLookHoverPopoverGroup
        @ObservedObject var stamp: Stamp

        var body: some View {
            Color.clear.frame(width: 80, height: 24)
                .screenLookHoverPopover(id: "outer", group: group, handlesTap: false, contentStamp: stamp.count) {
                    VStack {
                        Color.clear.frame(width: 120, height: 24)
                            .screenLookHoverPopover(id: "inner", group: group.submenu, handlesTap: false) { Color.clear.frame(width: 700, height: 24) }
                        WallSign(state: state, group: group.submenu) {}
                    }
                }
        }
    }
}

extension EveryScreenPictures {
    @Test func conversationPictures() async throws {
        let drew = Self.ai("Drew", "openai", "Checking the latest recording", speaking: true)
        let linda = Self.ai("Linda", "claude", "Reviewing today’s edit")
        var people = [drew, linda, Self.ada, Self.theo, Self.mina] + Self.eight.dropFirst(3)
        // The People panel shows a group while somebody in it can still be brought in, so who doesn't speak isn't on the call yet.
        for at in people.indices where !people[at].speaking { people[at].on_call = false }
        let app = try state(Array(people))
        let key = AIList.key(of:)
        let rows: [[String: Any]] = [
            ["id": key(drew), "key": key(drew), "pinned": true],
            ["id": "studio", "name": "Studio", "icon": "film"],
            ["id": key(linda), "key": key(linda), "parent": "studio"],
            ["id": key(Self.ada), "key": key(Self.ada), "parent": "studio"],
            ["id": "build", "name": "Engine room", "icon": "hammer"],
            ["id": key(Self.theo), "key": key(Self.theo), "parent": "build"],
            ["id": key(Self.mina), "key": key(Self.mina), "parent": "build"],
            ["id": "empty", "name": "Empty"]
        ]
        app.controlSocketSend = { _, _, _ in ["ok": true, "rows": rows] }
        app.aiList.know(Array(people))
        app.aiList.open()
        await app.aiList.settled()
        app.aiList.hears([key(drew)])
        let menu = PopoverView(state: app, maximumHeight: 700)
        try await draw("talk-menu", .none) { menu.padding(24) }
        try await draw("talk-controls", .bubble) { menu.controlsHoverPopoverView }
        try await draw("talk-people", .bubble) { menu.peoplePanel }
        let mac = PretendMac()
        let viewer = SurfaceViewerController(appState: app, surfaceHub: ActorSurfaceStreamHub(desktops: AIDesktops.pretend(mac), captureBackend: mac))
        defer { viewer.stop(); app.aiList.close() }
        viewer.open(actors: Array(people))
        try await draw("talk-wall", size: CGSize(width: 880, height: 630), turns: 12) {
            SurfaceViewerView(state: app, controller: viewer)
        }
        let computer = ComputerNow(entry: OwnComputer(name: "Mac 2", ssh: [], screen: true), state: .answers,
                                   last: ComputerAnswer(picture: PretendMac.picture("Edit")))
        let spot = WallSpot(tile: .fromComputer(computer), people: [linda, drew], on: ["Mac 2"])
        try await draw("talk-computer", size: CGSize(width: 880, height: 630), turns: 8) {
            ComputerCard(spot: spot, computer: computer, state: app, controller: viewer,
                         avatarKeys: PopoverView.distinctAvatarKeys(for: [linda, drew]), initialTalk: true)
        }
        viewer.focusActor(linda)
        try await draw("talk-linda", size: CGSize(width: 880, height: 590), turns: 12) {
            SurfaceViewerView(state: app, controller: viewer, initialTalk: true)
        }
        for dark in [false, true] { try await cascade(app, dark: dark) }
    }

    /// Enter actual registered hover triggers without moving the user's mouse or presenting a window.
    private func cascade(_ state: AppState, dark: Bool) async throws {
        let group = ScreenLookHoverPopoverGroup.xdive()
        group.ordersPanelFront = false
        group.surface = { content, shape in AnyView(content.popoverBubble(shape, blurs: false)) }
        let look: ColorScheme = dark ? .dark : .light
        let menu = PopoverView(state: state, hoverGroup: group, maximumHeight: 700)
            .environment(\.colorScheme, look).environment(\.livingAvatarStatic, true)
        let host = hidden(menu, size: CGSize(width: 540, height: 230))
        defer { group.dismissAll(); host.close() }
        host.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        try await settle(host)
        let bounds = try #require(NSScreen.main?.visibleFrame)
        host.setContentSize(try #require(host.contentView).fittingSize)
        host.setFrameTopLeftPoint(CGPoint(x: bounds.maxX - 30, y: bounds.maxY - 10))
        host.setFrameOrigin(CGPoint(x: bounds.maxX - host.frame.width - 30, y: host.frame.minY))
        try await settle(host)
        var windows: [NSWindow] = [host]
        for (level, id) in [(group, "people"), (group.submenu, "studio")] {
            let old = Set(windows.map(ObjectIdentifier.init))
            let origin = try #require(windows.last)
            // Enter the registered trigger without relying on AppKit view traversal order.
            level.beginHover(id: id)
            try await settle(origin, 8)
            try #require(level.activeID == id, "Expected \(id), got \(String(describing: level.activeID))")
            func itsPanel() -> ScreenLookHoverPopoverPanel? {
                NSApp.windows.compactMap { $0 as? ScreenLookHoverPopoverPanel }.first {
                    !old.contains(ObjectIdentifier($0)) && !$0.ordersFront && $0.triggerScreenRect.intersects(origin.frame)
                }
            }
            // A crowded Mac takes longer than the eight turns above.
            for _ in 0..<100 where itsPanel() == nil { try await settle(origin, 1) }
            let panel = try #require(itsPanel(), "No hidden panel for \(id)")
            #expect(!panel.isVisible && bounds.contains(panel.frame))
            try await settle(panel)
            windows.append(panel)
        }
        #expect(state.aiList.ids(among: state.liveAgents) == [state.actors[0].id])
        #expect(!state.live && !state.listening)
        let union = windows.reduce(CGRect.null) { $0.union($1.frame) }
        let images = try windows.map { window -> NSImage in
            let image = NSImage(size: window.frame.size)
            let view = try #require(window.contentView)
            image.addRepresentation(try #require(Self.drawn(view)))
            return image
        }
        let picture = hidden(
            ZStack(alignment: .topLeading) {
                Color(nsColor: .windowBackgroundColor)
                ForEach(windows.indices, id: \.self) { i in
                    let frame = windows[i].frame
                    Image(nsImage: images[i]).resizable().frame(width: frame.width, height: frame.height)
                        .shadow(radius: 5).offset(x: frame.minX - union.minX + 20, y: union.maxY - frame.maxY + 20)
                }
            }.environment(\.colorScheme, look), size: CGSize(width: union.width + 40, height: union.height + 40))
        picture.appearance = host.appearance
        try await settle(picture)
        try save(try #require(picture.contentView), "talk-cascade--" + (dark ? "dark" : "light"))
    }
}
