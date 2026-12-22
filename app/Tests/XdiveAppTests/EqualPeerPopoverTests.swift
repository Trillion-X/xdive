import AppKit
import Foundation
import SwiftUI
import Testing
@testable import XdiveApp
@testable import XdiveClient
@testable import XdiveCore

@MainActor
@Suite("Equal-Peer Multiplayer Popover Proofs & Direct Routing", .serialized)
struct EqualPeerPopoverTests {
    private func makeIsolatedState(suiteSuffix: String = UUID().uuidString) throws -> (AppState, UserDefaults, String) {
        let suite = "ai.xdive.equal-peer-tests.\(suiteSuffix)"
        let store = try #require(UserDefaults(suiteName: suite))
        store.removePersistentDomain(forName: suite)
        let state = AppState(store: store)
        state.status = .connected
        state.tasks = []
        state.actors = []
        state.pendingDecisions = []
        state.answer = nil
        state.answerIsProblem = false
        return (state, store, suite)
    }

    @Test func targetedActorIDsRoutesDirectlyToActorSteerWithoutMention() async throws {
        let (state, store, suite) = try makeIsolatedState(suiteSuffix: "direct-steer")
        defer { store.removePersistentDomain(forName: suite) }

        let installFresh = ActorSeen(
            id: "agy:install-fresh",
            name: "Install Fresh",
            voice: nil,
            working_on: "Reviewing popover",
            speaking: false,
            provider: "antigravity",
            on_call: true
        )
        let claude = ActorSeen(
            id: "claude:code-1",
            name: "Claude Code",
            voice: nil,
            working_on: "Listening",
            speaking: false,
            provider: "claude",
            on_call: true
        )
        state.actors = [installFresh, claude]

        // 1. Targeted peer with NO @mention routes strictly to targetedActorIDs
        let targetIDs = PopoverView.resolveOutgoingTargetIDs(
            text: "run tests right now",
            targetedActorIDs: [installFresh.id],
            visibleActors: [installFresh, claude]
        )
        #expect(targetIDs == [installFresh.id])

        // 2. Explicit @mention overrides targetedActorIDs
        let mentionIDs = PopoverView.resolveOutgoingTargetIDs(
            text: "@Claude Code check build",
            targetedActorIDs: [installFresh.id],
            visibleActors: [installFresh, claude]
        )
        #expect(mentionIDs == [claude.id])

        // 3. No target and no @mention broadcasts to all live peers (`[]`)
        let broadcastIDs = PopoverView.resolveOutgoingTargetIDs(
            text: "everyone look here",
            targetedActorIDs: [],
            visibleActors: [installFresh, claude]
        )
        #expect(broadcastIDs == [])

        // 4. `steerPeers` sends `op: actor_steer` with exact `targeted_actor_ids` (zero LLM middleman)
        var capturedOp: String?
        var capturedTargets: [String]?
        var capturedText: String?
        state.controlSocketSend = { _, payload, _ in
            capturedOp = payload["op"] as? String
            capturedTargets = payload["targeted_actor_ids"] as? [String]
            capturedText = payload["text"] as? String
            return ["ok": true]
        }

        let delivered = await state.steerPeers(targetIDs: targetIDs, text: "run tests right now")
        #expect(delivered == true)
        #expect(capturedOp == "actor_steer")
        #expect(capturedTargets == [installFresh.id])
        #expect(capturedText == "run tests right now")

        // 5. Disconnected target returns false immediately (no 35s wait)
        state.controlSocketSend = { _, _, _ in ["ok": false, "error": "peer disconnected"] }
        let failed = await state.steerPeers(targetIDs: [installFresh.id], text: "ping")
        #expect(failed == false)
    }

    @Test func popoverSourceHasZeroCoordinatorBossOrQwenLockStrings() throws {
        let popoverURL = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Sources/XdiveApp/PopoverView.swift")
        let source = try String(contentsOf: popoverURL, encoding: .utf8)

        for forbidden in [
            "coordinatorSection",
            "resolvedCoordinatorProvider",
            "CoordinatorHeaderWorkingBadge",
            "CoordinatorPulseDots",
            "CoordinatorShimmerLabel",
            "daemonCoordinator",
            "beginCoordinatorThinking",
            "state.ask(",
            "8181",
            "Qwen",
            "qwen",
            "No teammates connected",
            "Mention a teammate",
            "\"Coordinator\"",
        ] {
            #expect(!source.contains(forbidden), "PopoverView.swift must not contain '\(forbidden)'")
        }
    }

    @Test func rendersEqualPeerPopoverProofsInZeroPeerAndTwoPeerLightAndDark() throws {
        _ = NSApplication.shared
        let outDir = URL(fileURLWithPath: "/tmp/xdive-equal-peer-proofs", isDirectory: true)
        try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)

        let variants: [(label: String, actors: [ActorSeen], decision: CoordinatorDecisionItem?)] = [
            ("0peers", [], nil),
            (
                "2peers",
                [
                    ActorSeen(
                        id: "agy:install-fresh",
                        name: "Install Fresh",
                        voice: nil,
                        working_on: "Checking popover layout",
                        speaking: false,
                        provider: "antigravity",
                        on_call: true
                    ),
                    ActorSeen(
                        id: "claude:code-1",
                        name: "Claude Code",
                        voice: nil,
                        working_on: nil,
                        speaking: false,
                        provider: "claude",
                        on_call: true
                    ),
                ],
                nil
            ),
        ]

        for variant in variants {
            let (state, store, suite) = try makeIsolatedState(suiteSuffix: "proof-\(variant.label)")
            defer { store.removePersistentDomain(forName: suite) }
            state.actors = variant.actors
            if let decision = variant.decision {
                state.pendingDecisions = [decision]
            }

            for (scheme, appearanceName, modeName) in [
                (ColorScheme.light, NSAppearance.Name.aqua, "light"),
                (ColorScheme.dark, NSAppearance.Name.darkAqua, "dark"),
            ] {
                let appearance = try #require(NSAppearance(named: appearanceName))
                let view = PopoverView(
                    state: state,
                    showArrow: true,
                    arrowOffsetX: 180
                )
                .environment(\.colorScheme, scheme)
                .environment(\.popoverShotStatic, true)
                .environment(\.livingAvatarStatic, true)

                let renderer = ImageRenderer(content: view)
                renderer.scale = 2
                var cgImage: CGImage?
                appearance.performAsCurrentDrawingAppearance {
                    cgImage = renderer.cgImage
                }
                let img = try #require(cgImage, "Failed to render \(variant.label) \(modeName)")
                #expect(img.width == 720, "expected 360pt @2x = 720px, got \(img.width)")
                #expect(img.height > 200)

                let rep = NSBitmapImageRep(cgImage: img)
                let png = try #require(rep.representation(using: .png, properties: [:]))
                let fileURL = outDir.appendingPathComponent("popover-\(variant.label)-\(modeName).png")
                try png.write(to: fileURL)
            }
        }
    }
}
