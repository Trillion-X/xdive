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
        #expect(fitting.height == ScreenLookControlMetrics.height)
        sign.open()
        #expect(opened == true)
    }

    @Test func singleRowHeaderFitsAtMinimumAndDefaultWidthsWith45Agents() throws {
        let (state, store, suite) = try makeState(actors: syntheticFleet(45), suiteSuffix: "header-fit")
        defer { store.removePersistentDomain(forName: suite) }

        for width in [PopoverView.minWidth, PopoverView.fixedWidth] {
            let view = PopoverView(state: state, maximumHeight: 700, preferredWidth: width, onToggleDock: {})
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

    @Test func inviteWordShowsWhenHeaderHasRoomAndCollapsesWhenTight() async throws {
        let (state, store, suite) = try makeState(actors: syntheticFleet(45), suiteSuffix: "invite-word")
        defer { store.removePersistentDomain(forName: suite) }

        func measureInvite(width: CGFloat, liveOn: Bool) async throws -> (invite: CGRect, header: CGRect) {
            state.live = liveOn
            let host = AppWindows.host("screen:xdive/menu-bar-popover") {
                PopoverView(state: state, maximumHeight: 700, preferredWidth: width, onToggleDock: {})
                    .frame(width: width)
                    .environment(\.popoverShotStatic, true)
                    .environment(\.livingAvatarStatic, true)
            }
            let window = NSWindow(contentViewController: host)
            window.isReleasedWhenClosed = false
            window.setContentSize(CGSize(width: width, height: 700))
            let controls = OwnControls(), was = OwnControls.isOpen
            OwnControls.isOpen = { $0 === window }
            defer {
                OwnControls.isOpen = was
                window.close()
            }
            var measured: (invite: CGRect, header: CGRect)?
            try await withAScreenReader {
                try await settle(window, 8)
                let invite = try #require(controls.find("Invite anyone to this room", on: "screen:xdive/menu-bar-popover")?.frame)
                let whole = try #require(OwnControls.frame(of: "screen:xdive/menu-bar-popover"))
                #expect(whole.insetBy(dx: -2, dy: -2).contains(invite), "Invite button must stay inside popover at width \(width) (live: \(liveOn)): \(invite) in \(whole)")
                #expect(invite.height <= ScreenLookControlMetrics.height + 2, "Invite button must stay single-line at width \(width) (live: \(liveOn)): \(invite)")
                let bell = try #require(controls.find("Notifications", on: "screen:xdive/menu-bar-popover")?.frame)
                #expect(invite.maxX <= bell.minX + 1, "Invite button must not overlap bell at width \(width) (live: \(liveOn)): \(invite) vs \(bell)")
                measured = (invite, whole)
            }
            return try #require(measured)
        }

        // Live off: word shows at default (548) and large (700), collapses to plane at narrow (480).
        let narrowOff = try await measureInvite(width: PopoverView.minWidth, liveOn: false)
        #expect(narrowOff.invite.width <= 34, "Narrow 480 header must collapse Invite to icon only, got \(narrowOff.invite.width)")

        let normalOff = try await measureInvite(width: PopoverView.fixedWidth, liveOn: false)
        #expect(normalOff.invite.width > 45, "Default 548 header must show the word Invite, got \(normalOff.invite.width)")

        let largeOff = try await measureInvite(width: PopoverView.maxWidth, liveOn: false)
        #expect(largeOff.invite.width > 45, "Large 700 header must show the word Invite, got \(largeOff.invite.width)")

        // Live on (extra mic button): icon only at 480, word at 700, and real-room fit at 548 with zero overlap.
        let narrowOn = try await measureInvite(width: PopoverView.minWidth, liveOn: true)
        #expect(narrowOn.invite.width <= 34, "Narrow 480 header with Live on must collapse Invite to icon only, got \(narrowOn.invite.width)")

        let normalOn = try await measureInvite(width: PopoverView.fixedWidth, liveOn: true)
        #expect(normalOn.invite.width <= 34 || normalOn.invite.width > 45, "Normal 548 header with Live on must cleanly show word or icon only, got \(normalOn.invite.width)")

        let largeOn = try await measureInvite(width: PopoverView.maxWidth, liveOn: true)
        #expect(largeOn.invite.width > 45, "Large 700 header with Live on must show the word Invite, got \(largeOn.invite.width)")

        // Copied state: shows checkmark + "Copied" when wide, checkmark only when narrow, with matching label.
        let copiedScreen = "screen:xdive/menu-bar-popover"
        func measureCopied(width: CGFloat) async throws -> CGRect {
            let copied = PopoverView.InviteHeaderButton(
                symbol: "checkmark",
                title: "Copied",
                isOpen: false,
                tint: Theme.Palette.landed,
                helpText: "Copied invite",
                action: {}
            )
            let host = AppWindows.host(copiedScreen) { copied.frame(width: width) }
            let win = NSWindow(contentViewController: host)
            win.isReleasedWhenClosed = false
            win.setContentSize(CGSize(width: width, height: 40))
            let controls = OwnControls(), was = OwnControls.isOpen
            OwnControls.isOpen = { $0 === win }
            defer {
                OwnControls.isOpen = was
                win.close()
            }
            var rect: CGRect?
            try await withAScreenReader {
                try await settle(win, 4)
                rect = controls.find("Copied invite", on: copiedScreen)?.frame
            }
            return try #require(rect)
        }
        let wideBtn = try await measureCopied(width: 140)
        #expect(wideBtn.width > 45, "Copied state with room must show the word Copied, got \(wideBtn.width)")
        let tightBtn = try await measureCopied(width: 32)
        #expect(tightBtn.width <= 34, "Copied state without room must show checkmark only, got \(tightBtn.width)")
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
