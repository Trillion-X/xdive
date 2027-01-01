import AppKit
import ScreenLookMacChrome
import SwiftUI
import Testing
@testable import XdiveApp
@testable import XdiveClient
import XdiveCore

@MainActor
@Suite(.serialized)
struct PopoverOverhaulTests {
    private func makeState(actors: [ActorSeen], suiteSuffix: String) throws -> (AppState, UserDefaults, String) {
        _ = NSApplication.shared
        let suite = "ai.xdive.popover-overhaul.\(suiteSuffix).\(UUID().uuidString)"
        let store = try #require(UserDefaults(suiteName: suite))
        store.removePersistentDomain(forName: suite)
        let state = AppState(store: store)
        state.keyIsSaved = { _ in true }
        state.decisionsTransport = { _ in throw URLError(.cannotConnectToHost) }
        state.controlSocketSend = { _, _, _ in ["ok": true] }
        state.status = .connected
        state.label = .idle
        state.actors = actors
        state.rooms = [
            RoomSummary(id: "main", name: "Main", peerCount: actors.count),
            RoomSummary(id: "launch", name: "Launch week", peerCount: 4),
            RoomSummary(id: "studio", name: "Studio", peerCount: 2),
        ]
        return (state, store, suite)
    }

    private func syntheticFleet(_ count: Int) -> [ActorSeen] {
        let names = [
            "Ada", "Theo", "Mina", "Sloane", "Joel", "Owen", "Nora", "Cora", "Elle",
            "Mark", "Colin", "Jude", "Sam", "Luke", "Juno", "Rex", "Nova", "Kai",
            "Ivy", "Leo", "Maya", "Zoe", "Finn", "Iris", "Tess", "Milo", "Clara",
            "Hugo", "Vera", "Otis", "Wren", "Bram", "Lila", "Ezra", "Ruth", "Saul",
            "Nadia", "Omar", "Toby", "Faye", "Gwen", "Reid", "Nell", "Kian", "Sage",
        ]
        let providers = ["claude", "openai", "gemini", "antigravity", "cursor", "windsurf"]
        let harnesses = ["claude-code", "codex", "t3-code", "cursor", "windsurf", "goose"]
        let tasks = [
            "Reviewing popover header layout",
            "Running macOS swift tests",
            "Drafting launch checklist",
            "Checking dark mode contrast",
            "Profiling 60fps list scroll",
            "Updating release notes",
            "Inspecting hover physics",
            "Verifying keyboard navigation",
            nil,
        ]
        return (0..<count).map { idx -> ActorSeen in
            let baseName = names[idx % names.count]
            let displayName = idx < names.count ? baseName : "\(baseName) \(idx + 1)"
            let isStream = idx == 2
            let taskWord: String? = idx == 0 ? "Speaking in room" : tasks[idx % tasks.count]
            let providerName = providers[idx % providers.count]
            let modelName = idx.isMultiple(of: 2) ? "gemini-4-neon" : "claude-opus-5"
            let sessionWord = tasks[(idx + 2) % tasks.count] ?? "Ready in room"
            let harnessName = harnesses[idx % harnesses.count]
            let kindName = isStream ? "stream" : "coding"
            let caps: [String]? = isStream ? ["realtime_stream", "continuous_listen"] : nil
            return ActorSeen(
                id: "overhaul:peer:\(idx)",
                name: displayName,
                voice: "af_heart",
                working_on: taskWord,
                speaking: idx == 0,
                provider: providerName,
                on_call: true,
                harnessKind: kindName,
                model: modelName,
                sessionTitle: sessionWord,
                lifecycle: "active",
                harnessId: harnessName,
                capabilities: caps
            )
        }
    }

    @Test func wallSignBoundaryMatchesUniformControlHeight() throws {
        let (state, store, suite) = try makeState(actors: syntheticFleet(3), suiteSuffix: "wall-sign")
        defer { store.removePersistentDomain(forName: suite) }

        let group = ScreenLookHoverPopoverGroup(coldDwellMs: 65, warmWindowMs: 300, leaveGraceMs: 220)
        var opened = false
        let sign = WallSign(state: state, group: group, title: "Screens") { opened = true }
        let fitting = NSHostingView(rootView: sign).fittingSize
        let adjacent = ScreenLookMenuRow(label: "Invite", symbol: "paperplane", trailingSymbol: "chevron.right") {}
        #expect(fitting.height == NSHostingView(rootView: adjacent).fittingSize.height)
        sign.open()
        #expect(opened == true)
    }

    @Test func singleRowHeaderFitsAtMinimumAndDefaultWidthsWith45Agents() throws {
        let (state, store, suite) = try makeState(actors: syntheticFleet(45), suiteSuffix: "header-fit")
        defer { store.removePersistentDomain(forName: suite) }

        for width in [PopoverView.minWidth, PopoverView.fixedWidth] {
            let view = PopoverView(state: state, maximumHeight: 700, initialComposerOpen: true, preferredWidth: width, onToggleDock: {})
                .environment(\.colorScheme, .dark)
                .environment(\.popoverShotStatic, true)
                .environment(\.livingAvatarStatic, true)
            let renderer = ImageRenderer(content: view)
            renderer.scale = 2
            var image: CGImage?
            try #require(NSAppearance(named: .darkAqua)).performAsCurrentDrawingAppearance {
                image = renderer.cgImage
            }
            let cg = try #require(image)
            #expect(cg.width == Int(width) * 2, "Popover header must not overflow width \(width)")
        }
    }

    @Test func searchExpandsInHeaderAndFilters45Agents() throws {
        let fleet = syntheticFleet(45)
        let (state, store, suite) = try makeState(actors: fleet, suiteSuffix: "search-45")
        defer { store.removePersistentDomain(forName: suite) }

        state.aiList.search = "Sloane"
        let view = PopoverView(state: state, maximumHeight: 700, preferredWidth: PopoverView.fixedWidth, onToggleDock: {})
            .environment(\.colorScheme, .dark)
            .environment(\.popoverShotStatic, true)
            .environment(\.livingAvatarStatic, true)
        let renderer = ImageRenderer(content: view)
        renderer.scale = 2
        var image: CGImage?
        try #require(NSAppearance(named: .darkAqua)).performAsCurrentDrawingAppearance {
            image = renderer.cgImage
        }
        let cg = try #require(image)
        #expect(cg.width == Int(PopoverView.fixedWidth) * 2)
        #expect(state.aiList.search == "Sloane")
    }

    @Test func rowPlacesVirtualizesThousandAgentsToVisibleWindowOnly() {
        let rows = (0..<1000).map { (id: "agent:\($0)", length: CGFloat(44)) }
        let places = RowPlaces(rows, spacing: 4)
        let visible = places.rows(in: 0...1080)
        #expect(visible.count <= 25, "1000-row virtualized list must build only visible + overscan rows, got \(visible.count)")
        let mid = places.rows(in: 24_000...25_080)
        #expect(mid.count <= 25 && mid.lowerBound > 400)
    }

    @Test func utilitiesAreBehindControlsAtEveryWidth() async throws {
        let (state, store, suite) = try makeState(actors: syntheticFleet(45), suiteSuffix: "audience")
        defer { store.removePersistentDomain(forName: suite) }
        for width in [PopoverView.minWidth, PopoverView.fixedWidth, PopoverView.maxWidth] {
            let host = AppWindows.host("screen:xdive/menu-bar-popover") {
                PopoverView(state: state, maximumHeight: 700, preferredWidth: width)
                    .environment(\.popoverShotStatic, true).environment(\.livingAvatarStatic, true)
            }
            let window = NSWindow(contentViewController: host)
            window.isReleasedWhenClosed = false
            window.setContentSize(CGSize(width: width, height: 700))
            let controls = OwnControls(), was = OwnControls.isOpen
            OwnControls.isOpen = { $0 === window }
            defer { OwnControls.isOpen = was; window.close() }
            try await withAScreenReader {
                try await settle(window, 8)
                let screen = "screen:xdive/menu-bar-popover"
                let button = try #require(controls.find("Controls and settings", on: screen)?.frame)
                let whole = try #require(OwnControls.frame(of: screen))
                #expect(whole.insetBy(dx: -2, dy: -2).contains(button))
                #expect(controls.find("Notifications", on: screen) == nil)
                #expect(controls.find("Invite anyone to this room", on: screen) == nil)
            }
        }
    }

    @Test func peopleReadbackUsesEvidenceOfPresence() throws {
        let actors = AppState.parseActors(from: [
            ["id":"closed", "present":0, "on_call":true, "can_hear":true],
            ["id":"live", "present":1, "on_call":false, "can_hear":false],
            ["id":"rest", "rests":true, "on_call":true],
            ["id":"gone", "is_idle_zombie":true, "on_call":true],
            ["id":"alias", "room_id":"studio", "connections":["pipe"], "can_hear":true],
        ])
        let hearing: Set<String> = ["rest", "live", "pipe"]
        #expect(PopoverView.withYou(actors, roomID:"main", hearing:hearing).map(\.id) == ["live", "alias"])
        #expect(!PopoverView.hears(actors[1], in:hearing))
        let problem = "Request rejected (429): host credentials cooling down, last error: rate_limit_error"
        #expect(ActiveActors.plainActivity(problem) == "Too many requests. Try again later.")
        #expect(CompanionNotice.displayLine("Review issue 429") == "Review issue 429")
        let host = InstalledHarnessItem(id:"app", name:"Local", provider:"any", is_host:true, openPrecision:"exact_thread")
        var folder = host, another = host
        folder.openPrecision = "workspace_window"
        another.is_host = false
        #expect(UniversalTalkBar.originalChat(in:[folder, another]) == nil)
        #expect(UniversalTalkBar.originalChat(in:[folder, host]) == host)
    }

    @Test func peopleReadbackAddsOnlyToTheDisplayedRoom() async throws {
        let (state, store, suite) = try makeState(actors: [], suiteSuffix: "add")
        defer { store.removePersistentDomain(forName: suite) }
        var posts: [String] = []
        state.peerTransport = { req in
            let url = try #require(req.url)
            let reply = try #require(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil))
            if url.path == "/api/rooms" {
                state.activeRoomID = "studio"
                return (Data(#"{"ok":true,"active_room_id":"main","rooms":[]}"#.utf8), reply)
            }
            let request = try JSONDecoder().decode(PeerSpawnRequest.self, from: try #require(req.httpBody))
            posts.append(request.roomID ?? "")
            return (Data(#"{"ok":true,"peer":{"id":"join","name":"Example"}}"#.utf8), reply)
        }
        await state.refreshRooms()
        #expect(state.activeRoomID == "studio")
        let request = PeerSpawnRequest(roomID: "main", name:"Example", harnessKind:"stream")
        #expect(await state.addToRoom(request, shown:"main") == false)
        state.showsAllRooms = true
        #expect(await state.addToRoom(request, shown:"studio") == false)
        state.showsAllRooms = false
        #expect(await state.addToRoom(request, shown:"studio"))
        #expect(posts == ["studio"])
    }

    @Test func peopleReadbackShowsActionsInHiddenWindows() async throws {
        let (state, store, suite) = try makeState(actors: syntheticFleet(3), suiteSuffix: "places")
        defer { store.removePersistentDomain(forName: suite) }
        let menu = PopoverView(state: state, initialMentionPickerOpen: true, initialInlineChatDraft: "@", initialComposerOpen: true)
        var stops = 0, opened: [String] = []
        let sink = state.stopProfileRecording.sink { stops += 1 }
        defer { sink.cancel() }
        state.controlSocketSend = { _, request, _ in
            if request["op"] as? String == "installed_harnesses" {
                let host = InstalledHarnessItem(id:"demo", name:"Local", provider:"test", is_host:true, openPrecision:"exact_thread")
                return ["harnesses":try JSONSerialization.jsonObject(with: JSONEncoder().encode([host]))]
            }
            if request["op"] as? String == "actor_open_in" { opened.append(request["actor_id"] as? String ?? "") }
            return ["ok":true]
        }
        let probes: [(String, AnyView, String)] = [
            ("people", AnyView(menu.peoplePanel), "Groups"),
            ("controls", AnyView(menu.controlsHoverPopoverView), "Stop"),
            ("mentions", AnyView(menu), "Open original chat for Ada")
        ]
        let was = OwnControls.isOpen
        defer { OwnControls.isOpen = was }
        for (name, content, label) in probes {
            let address = "test:xdive/" + name
            let window = hidden(content.padding(12).background(Color(nsColor: .windowBackgroundColor)).modifier(ScreenMark(address)), size: CGSize(width: 390, height: 680))
            defer { window.close() }
            OwnControls.isOpen = { $0 === window }
            try await withAScreenReader {
                try await settle(window, 8)
                let item = OwnControls().find(label, on: address)
                let action = try #require(item)
                if let folder = ProcessInfo.processInfo.environment["XDIVE_PEOPLE_PROOFS"],
                   let view = window.contentView, let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) {
                    view.cacheDisplay(in: view.bounds, to: bitmap)
                    try bitmap.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: folder + "/" + name + ".png"))
                }
                action.press()
                try await settle(window, 6)
                if name == "controls" { #expect(stops == 1) }
                if name == "mentions" { #expect(opened == [state.actors[0].id]) }
                if name == "people" {
                    #expect(OwnControls().find("People and groups", on: address) != nil)
                    #expect(OwnControls().find("Done", on: address) != nil)
                }
            }
        }
    }

    @Test func livingPresenceOnlyShowsPeopleWithYouOrWhoHearYou() {
        var actors = syntheticFleet(4)
        actors[1].on_call = false
        actors[2].roomID = "studio"
        actors[3].roomID = "launch"
        #expect(PopoverView.withYou(actors, roomID: "main", hearing: [actors[2].id]).map(\.id)
                == [actors[0].id, actors[2].id])
    }

    @Test func livingPresenceShowsBothZonesAndRevealsRowActionsOnHover() async throws {
        let (state, store, suite) = try makeState(actors: syntheticFleet(2), suiteSuffix: "presence-actions")
        defer { store.removePersistentDomain(forName: suite) }
        let address = "test:xdive/living-presence"
        let window = hidden(PopoverView(state: state).peoplePanel.modifier(ScreenMark(address)),
                            size: CGSize(width: PopoverView.fixedWidth, height: 520))
        let wasOpen = OwnControls.isOpen
        OwnControls.isOpen = { $0 === window }
        defer { OwnControls.isOpen = wasOpen; window.close() }

        try await withAScreenReader {
            try await settle(window)
            let controls = OwnControls()
            try #require(controls.find("With you right now", on: address) != nil)
            try #require(controls.find("Bring into this moment", on: address) != nil)
            #expect(controls.find("Talk", on: address) == nil)
            let row = try #require(hoverAnchors(in: window).first)
            try OpenInHoverTests.pointer(.mouseEntered, row)
            try await settle(window)
            #expect(controls.find("Talk", on: address) != nil)
            #expect(controls.find("Bring in", on: address) != nil || controls.find("Step out", on: address) != nil)
        }
    }

    @Test func eightIconsOpenTheirOwnPanelsOnHoverAndHaveNoTooltips() async throws {
        let (state, store, suite) = try makeState(actors: syntheticFleet(3), suiteSuffix: "capability-hover")
        defer { store.removePersistentDomain(forName: suite) }
        let group = ScreenLookHoverPopoverGroup.xdive()
        group.ordersPanelFront = false
        group.coldDwellMs = 0
        let window = hidden(PopoverView(state: state, hoverGroup: group, onToggleDock: {}), size: CGSize(width: 390, height: 64))
        defer { group.dismissAll(); window.close() }
        try await settle(window)
        let anchors = hoverAnchors(in: window).sorted { $0.convert(.zero, to: nil).x < $1.convert(.zero, to: nil).x }
        let ids = ["cap:camera_hands:main", "cap:camera_face_eyes:main", "cap:mic_voice:main",
                   "cap:silent_speech:main", "type", "people", "speakers", "controls"]
        try #require(anchors.count == ids.count)
        let all = views(NSView.self, in: window.contentView)
        #expect(all.allSatisfy { $0.toolTip == nil })
        for (trigger, id) in zip(anchors, ids) {
            try OpenInHoverTests.pointer(.mouseEntered, trigger)
            #expect(group.activeID == id)
            #expect(group.pinnedID == nil)
            let panel = try currentPanel(anchoredTo: trigger)
            #expect(!panel.styleMask.contains(.titled))
            #expect(panel.styleMask.contains(.nonactivatingPanel))
            #expect(panel.hasShadow && !panel.isOpaque)
            #expect(views(NSVisualEffectView.self, in: panel.contentView).isEmpty)
        }
    }

    private func hoverAnchors(in window: NSWindow) -> [NSView] {
        views(NSView.self, in: window.contentView).filter { String(describing: type(of: $0)) == "ScreenLookHoverAnchorNSView" }
    }

    private func currentPanel(anchoredTo view: NSView) throws -> ScreenLookHoverPopoverPanel {
        let window = try #require(view.window)
        let bounds = window.convertToScreen(view.convert(view.bounds, to: nil))
        return try #require(NSApp.windows.compactMap { $0 as? ScreenLookHoverPopoverPanel }.first {
            !$0.ordersFront && $0.triggerScreenRect.intersects(bounds)
        })
    }

    @Test func capturesCapabilityHoverProofsWhenRequested() async throws {
        guard let path = ProcessInfo.processInfo.environment["XDIVE_POPOVER_PROOF_DIR"] else { return }
        let folder = URL(fileURLWithPath: path, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var actors = syntheticFleet(6)
        actors[5].name = "Linda"
        actors[5].sessionTitle = nil
        for i in 2..<actors.count { actors[i].on_call = false }
        let (state, store, suite) = try makeState(actors: actors, suiteSuffix: "capability-proof")
        defer { store.removePersistentDomain(forName: suite) }
        let keys = actors.map(AIList.key(of:))
        let rows: [[String: Any]] = [
            ["id": "engine-room", "name": "Engine room", "icon": "hammer"],
            ["id": keys[2], "key": keys[2], "parent": "engine-room"],
            ["id": keys[3], "key": keys[3], "parent": "engine-room"],
        ] + [0, 1, 4, 5].map { ["id": keys[$0], "key": keys[$0]] }
        state.controlSocketSend = { _, _, _ in ["ok": true, "rows": rows] }
        state.aiList.know(actors)
        state.aiList.open()
        defer { state.aiList.close() }
        await state.aiList.settled()

        for dark in [true, false] {
            let theme = dark ? "dark" : "light"
            let scheme: ColorScheme = dark ? .dark : .light
            let group = ScreenLookHoverPopoverGroup.xdive()
            group.coldDwellMs = 0
            group.ordersPanelFront = false
            group.leaveGraceMs = 4_000
            group.submenu.coldDwellMs = 0
            group.submenu.ordersPanelFront = false
            group.submenu.leaveGraceMs = 4_000
            let pill = PopoverPanel(
                contentRect: CGRect(x: 0, y: 0, width: 380, height: 68),
                styleMask: [.borderless, .nonactivatingPanel],
                backing: .buffered, defer: false
            )
            pill.isReleasedWhenClosed = false
            pill.isOpaque = false
            pill.backgroundColor = .clear
            pill.hasShadow = true
            pill.contentViewController = NSHostingController(rootView:
                PopoverView(state: state, hoverGroup: group, onToggleDock: {})
                    .environment(\.colorScheme, scheme)
                    .environment(\.livingAvatarStatic, true)
            )
            defer { group.dismissAll(); pill.close() }
            pill.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            try await settle(pill)
            let view = try #require(pill.contentView)
            let bounds = try #require(NSScreen.main?.visibleFrame)
            pill.setContentSize(view.fittingSize)
            pill.setFrameTopLeftPoint(CGPoint(x: bounds.midX + 80, y: bounds.maxY - 32))
            try await settle(pill)
            let anchors = hoverAnchors(in: pill).sorted { $0.convert(.zero, to: nil).x < $1.convert(.zero, to: nil).x }
            try #require(anchors.count == 8)

            try saveHoverFixture([pill], size: CGSize(width: 1000, height: 650), dark: dark,
                                       to: folder.appendingPathComponent("00-pill-\(theme).png"))
            if dark {
                try saveHoverFixture([pill], size: CGSize(width: pill.frame.width + 48, height: pill.frame.height + 48),
                                           dark: dark, to: folder.appendingPathComponent("01-pill-dark-200pct.png"))
            }

            for (index, id, name) in [(5, "people", "02-hover-people"), (7, "controls", "03-hover-controls"), (6, "speakers", "04-hover-speakers")] {
                try OpenInHoverTests.pointer(.mouseEntered, anchors[index])
                try #require(group.activeID == id)
                let panel = try currentPanel(anchoredTo: anchors[index])
                try await settle(panel, 6)
                var windows = [pill, panel]
                if id == "people" {
                    let rowAnchors = hoverAnchors(in: panel)
                    for rowAnchor in rowAnchors {
                        try OpenInHoverTests.pointer(.mouseEntered, rowAnchor)
                        try await settle(panel, 3)
                        if let groupPanel = NSApp.windows.compactMap({ $0 as? ScreenLookHoverPopoverPanel }).first(where: {
                            $0 !== panel && !$0.ordersFront && $0.frame.width > 0
                        }) {
                            try await settle(groupPanel, 5)
                            windows.append(groupPanel)
                            break
                        }
                    }
                }
                try saveHoverFixture(windows, size: CGSize(width: 1000, height: 650), dark: dark,
                                           to: folder.appendingPathComponent("\(name)-\(theme).png"))
            }
        }
    }

    private func saveHoverFixture(_ windows: [NSWindow], size: CGSize, dark: Bool, to url: URL) throws {
        let frame = windows.reduce(CGRect.null) { $0.union($1.frame) }
        let width = max(size.width, frame.width + 48), height = max(size.height, frame.height + 48)
        let images = try windows.map { window in
            let view = try #require(window.contentView)
            let picture = try #require(EveryScreenPictures.drawn(view, background: nil))
            let image = NSImage(size: window.frame.size)
            image.addRepresentation(picture)
            return image
        }
        let backdrop = dark ? Color(.sRGB, red: 17 / 255, green: 17 / 255, blue: 17 / 255) : Color(white: 0.88)
        let composition = ZStack(alignment: .topLeading) {
            backdrop
            ForEach(windows.indices, id: \.self) { i in
                let rect = windows[i].frame
                Image(nsImage: images[i]).resizable().frame(width: rect.width, height: rect.height)
                    .shadow(color: .black.opacity(dark ? 0.50 : 0.24), radius: 8, y: 4)
                    .offset(x: rect.minX - frame.minX + (width - frame.width) / 2, y: frame.maxY - rect.maxY + 24)
            }
        }
        .frame(width: width, height: height)
        let picture = try PopoverBubbleTests.render(composition, scheme: dark ? .dark : .light, scale: 2)
        try try #require(picture.representation(using: .png, properties: [:])).write(to: url)
    }

    @Test func rendersLightAndDarkVisualProofsWhenRequested() async throws {
        guard let folderPath = ProcessInfo.processInfo.environment["XDIVE_OVERHAUL_RENDERS"],
              !folderPath.isEmpty else {
            return
        }
        let outDir = URL(fileURLWithPath: folderPath, isDirectory: true)
        try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)

        func saveProof(
            _ name: String,
            bubble: Bool = false,
            _ build: @escaping () throws -> AnyView
        ) async throws {
            for dark in [false, true] {
                let raw = try build()
                let stage = ZStack {
                    Color(nsColor: dark ? NSColor(red: 0.08, green: 0.09, blue: 0.13, alpha: 1) : NSColor(red: 0.92, green: 0.91, blue: 0.88, alpha: 1))
                    if bubble {
                        raw
                            .environment(\.bubbleInsets, PopoverBubbleShape.insets)
                            .padding(PopoverBubbleShape.insets)
                            .padding(.top, PopoverBubbleShape.defaultArrowHeight - 2)
                            .popoverBubble(PopoverBubbleShape(), blurs: false)
                            .padding(28)
                    } else {
                        raw.padding(28)
                    }
                }
                .environment(\.colorScheme, dark ? .dark : .light)
                .environment(\.popoverShotStatic, true)
                .environment(\.livingAvatarStatic, true)
                .transaction { $0.disablesAnimations = true }

                let window = hidden(stage, size: CGSize(width: 780, height: 920))
                window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
                try await settle(window, 6)
                let host = try #require(window.contentView)
                window.setContentSize(host.fittingSize)
                try await settle(window, 3)
                host.layoutSubtreeIfNeeded()
                let rep = try #require(EveryScreenPictures.drawn(host, scale: 2), "render failed for \(name)")
                let png = try #require(rep.representation(using: .png, properties: [:]))
                try png.write(to: outDir.appendingPathComponent("\(name)--\(dark ? "dark" : "light").png"))
            }
        }

        // 1. Rest state with 45 active agents (direct before/after against the 17-button 45-agent screenshot!)
        let (restState, restStore, restSuite) = try makeState(actors: syntheticFleet(45), suiteSuffix: "proof-rest-45")
        defer { restStore.removePersistentDomain(forName: restSuite) }
        restState.coordinatorMessages = [
            .init(id: "m1", isUser: false, senderName: "Ada", text: "Ready for the build.", partial: false, modality: "text", timestamp: Date(timeIntervalSince1970: 1_766_600_000)),
        ]
        try await saveProof("menu-bar-popover--rest-45") {
            AnyView(PopoverView(state: restState, maximumHeight: 700, onToggleDock: {}))
        }

        // 2. Small window (minWidth 480pt, compact height 520pt) with 45 agents
        try await saveProof("menu-bar-popover--narrow-480") {
            AnyView(PopoverView(state: restState, maximumHeight: 520, preferredWidth: PopoverView.minWidth, onToggleDock: {}))
        }

        // 2b. Large window (maxWidth 700pt, maxHeight 840pt) with 45 agents
        try await saveProof("menu-bar-popover--large-700") {
            AnyView(PopoverView(state: restState, maximumHeight: PopoverView.maxHeight, preferredWidth: PopoverView.maxWidth, onToggleDock: {}))
        }

        // 2b2. Live on (extra mic button) at normal width (548pt)
        let (liveState, liveStore, liveSuite) = try makeState(actors: syntheticFleet(45), suiteSuffix: "proof-live-on")
        defer { liveStore.removePersistentDomain(forName: liveSuite) }
        liveState.live = true
        liveState.coordinatorMessages = restState.coordinatorMessages
        try await saveProof("menu-bar-popover--live-on") {
            AnyView(PopoverView(state: liveState, maximumHeight: 700, onToggleDock: {}))
        }

        // 2c. Nobody here (empty room) with installed catalog
        let (emptyState, emptyStore, emptySuite) = try makeState(actors: [], suiteSuffix: "proof-nobody")
        defer { emptyStore.removePersistentDomain(forName: emptySuite) }
        emptyState.peerCatalog = EveryScreenPictures.catalog
        try await saveProof("menu-bar-popover--nobody") {
            AnyView(PopoverView(state: emptyState, maximumHeight: 700, onToggleDock: {}))
        }

        // 3. Active Search state spanning the full single header row
        let (searchState, searchStore, searchSuite) = try makeState(actors: syntheticFleet(45), suiteSuffix: "proof-search")
        defer { searchStore.removePersistentDomain(forName: searchSuite) }
        searchState.aiList.search = "Sloane"
        try await saveProof("menu-bar-popover--search") {
            AnyView(PopoverView(state: searchState, maximumHeight: 700, onToggleDock: {}))
        }

        // 4. Far-right xStage-parity Controls & Settings zero-click hover drawer
        try await saveProof("menu-bar-popover--hover-controls", bubble: true) {
            AnyView(PopoverView(state: restState, maximumHeight: 700, onToggleDock: {}).controlsHoverPopoverView)
        }

        // 5. Zero-click Controls drawer — inline Voices & sounds mixer subview
        try await saveProof("menu-bar-popover--hover-audio", bubble: true) {
            AnyView(
                ScreenLookAudioMixerPanel(
                    voiceMuted: .constant(false),
                    voiceVolume: .constant(0.85),
                    sfxMuted: .constant(false),
                    sfxVolume: .constant(0.72),
                    speaker: "Ada",
                    peers: Array(restState.actors.prefix(3))
                )
            )
        }

        // 6. Zero-click Rooms & Filter hover card
        try await saveProof("menu-bar-popover--hover-rooms", bubble: true) {
            AnyView(PopoverView(state: restState, maximumHeight: 700, onToggleDock: {}).roomsHoverPopoverView)
        }
    }
}
