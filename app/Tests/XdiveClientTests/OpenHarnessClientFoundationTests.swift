import Foundation
import Testing
@testable import XdiveClient
@testable import XdiveCore

@Suite struct OpenHarnessClientFoundationTests {
    @Test func activeActorsStripPreservesIdleReadyAndRoutesDormantToDrawer() {
        let activePeer = ActorSeen(
            id: "agy:active-1",
            name: "Emma",
            voice: "af_heart",
            working_on: "Editing state.rs",
            speaking: false,
            provider: "antigravity",
            on_call: true,
            sessionTitle: "Trillion's Custom AI Computer Hardware",
            lifecycle: "active",
            idleSeconds: 5
        )
        // Finished turn: idle_ready MUST remain in visible even if on_call is false or stale is_idle_zombie is true!
        let idleReadyPeer = ActorSeen(
            id: "agy:idle-ready-2",
            name: "Robbie",
            voice: "am_michael",
            working_on: nil,
            speaking: false,
            provider: "antigravity",
            on_call: false,
            is_idle_zombie: true,
            sessionTitle: "neon lead for lots of stuff",
            lifecycle: "idle_ready",
            idleSeconds: 360
        )
        let dormantPeer = ActorSeen(
            id: "agy:dormant-3",
            name: "Freya",
            voice: "bf_emma",
            working_on: nil,
            speaking: false,
            provider: "antigravity",
            on_call: false,
            sessionTitle: "Connect Shopify Across Agents",
            lifecycle: "dormant",
            idleSeconds: 3600
        )
        let archivedPeer = ActorSeen(
            id: "agy:archived-4",
            name: "OldSeat",
            voice: "af_bella",
            working_on: nil,
            speaking: false,
            provider: "antigravity",
            on_call: false,
            lifecycle: "archived",
            idleSeconds: 86400
        )
        let legacyZombie = ActorSeen(
            id: "proc:legacy:999",
            name: "BackgroundShell",
            voice: "am_adam",
            working_on: nil,
            speaking: false,
            provider: nil,
            on_call: false,
            is_idle_zombie: true
        )

        let strip = ActiveActors.strip(
            from: [dormantPeer, idleReadyPeer, archivedPeer, legacyZombie, activePeer]
        )

        #expect(strip.visible.map(\.id) == ["agy:active-1", "agy:idle-ready-2"])
        #expect(strip.dormantDrawer.map(\.id) == ["agy:dormant-3"])
        #expect(strip.idleZombies.map(\.id) == ["proc:legacy:999"])
        #expect(!strip.idleZombies.contains(where: { $0.id == "agy:idle-ready-2" }))
        #expect(!strip.visible.contains(where: { $0.id == "agy:archived-4" }))
        #expect(!strip.dormantDrawer.contains(where: { $0.id == "agy:archived-4" }))
    }

    @MainActor @Test func agentOpenInPopoverPrecisionBadgesAndReorderHelpers() {
        let threadHost = InstalledHarnessItem(
            id: "codex",
            name: "Codex",
            provider: "openai",
            is_host: true,
            isFavorite: true,
            openPrecision: "exact_thread"
        )
        let folderPeer = InstalledHarnessItem(
            id: "cursor",
            name: "Cursor",
            provider: "cursor",
            openPrecision: "workspace_app"
        )
        let cliPeer = InstalledHarnessItem(
            id: "claude-code",
            name: "Claude Code",
            provider: "claude",
            launch_kind: "terminal",
            openPrecision: "terminal_resume"
        )
        let legacyHost = InstalledHarnessItem(
            id: "antigravity",
            name: "Antigravity",
            provider: "antigravity",
            is_host: true
        )

        #expect(AgentOpenInPopover.precisionBadge(for: threadHost)?.label == "Thread")
        #expect(AgentOpenInPopover.precisionBadge(for: threadHost)?.highlighted == true)
        #expect(AgentOpenInPopover.precisionBadge(for: folderPeer)?.label == "Folder")
        #expect(AgentOpenInPopover.precisionBadge(for: folderPeer)?.highlighted == false)
        #expect(AgentOpenInPopover.precisionBadge(for: cliPeer) == nil)
        let sameApp = InstalledHarnessItem(id: "codex-cli", name: "Codex CLI", provider: "openai", launch_kind: "terminal")
        #expect(AgentOpenInPopover.precisionBadge(for: sameApp) == nil)
        #expect(AgentOpenInPopover.apps([sameApp, folderPeer, threadHost, folderPeer]).map(\.id) == ["codex", "cursor"])
        #expect(AgentOpenInPopover.precisionBadge(for: legacyHost)?.label == "Live")
        #expect(AgentOpenInPopover.precisionBadge(for: legacyHost)?.highlighted == true)

        let ids = ["codex", "cursor", "claude-code"]
        #expect(AgentOpenInPopover.reorderedIDs(from: ids, movingID: "claude-code", to: "codex") == ["claude-code", "codex", "cursor"])
        #expect(AgentOpenInPopover.movedIDs(from: ids, id: "cursor", delta: -1) == ["cursor", "codex", "claude-code"])
        #expect(AgentOpenInPopover.movedIDs(from: ids, id: "codex", delta: -1) == nil)
    }

    @Test func windowFocusRouterMatchesCandidatesWithoutHardcodedAppNames() {
        let titles = ["Welcome", "xdive — Protocol.swift", "Notes"]
        #expect(WindowFocusRouter.matchingWindowIndex(windowTitles: titles, titleCandidates: ["nonexistent", "protocol.swift"]) == 1)
        #expect(WindowFocusRouter.matchingWindowIndex(windowTitles: titles, titleCandidates: ["does-not-exist"]) == nil)
        #expect(WindowFocusRouter.matchingWindowIndex(windowTitles: titles, titleCandidates: []) == 0)
        #expect(WindowFocusRouter.matchingWindowIndex(windowTitles: [], titleCandidates: ["xdive"]) == nil)
        #expect(WindowFocusRouter.focus(bundleIDs: [], titleCandidates: ["xdive"]) == false)
    }

    @Test func windowMatcherDerivesHintsFromActorDataWithoutClosedSwitch() {
        let customActor = ActorSeen(
            id: "peer:custom-9",
            name: "Vega",
            voice: nil,
            working_on: "Inspecting layout",
            speaking: false,
            provider: nil,
            on_call: true,
            cwd: "/srv/test-home/dev/quantum-engine",
            harnessId: "quantum-ide-v9",
            windowTitle: "quantum-engine — Main.swift"
        )
        let hints = ActorSurfaceWindowMatcher.appHints(for: customActor)
        #expect(hints.contains("quantum-engine — main.swift"))
        #expect(hints.contains("quantum-engine"))
        #expect(hints.contains("quantum ide v9"))

        let candidates = [
            ActorSurfaceWindowCandidate(
                windowID: 101,
                appName: "Quantum IDE v9",
                bundleIdentifier: "dev.quantum.ide",
                title: "quantum-engine — Main.swift",
                bounds: CGRect(x: 0, y: 0, width: 1200, height: 800)
            ),
            ActorSurfaceWindowCandidate(
                windowID: 102,
                appName: "Music",
                bundleIdentifier: "com.apple.Music",
                title: "Playlist",
                bounds: CGRect(x: 0, y: 0, width: 900, height: 600)
            ),
        ]
        let matched = ActorSurfaceWindowMatcher.bestMatch(for: customActor, in: candidates)
        #expect(matched?.windowID == 101)
    }
}
