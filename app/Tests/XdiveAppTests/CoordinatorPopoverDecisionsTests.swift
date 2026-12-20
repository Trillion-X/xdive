import AppKit
import Combine
import Foundation
import SwiftUI
import Testing
@testable import XdiveApp
@testable import XdiveClient
@testable import XdiveCore

@MainActor
struct CoordinatorPopoverDecisionsTests {
    private func makeIsolatedState(suiteSuffix: String = UUID().uuidString) throws -> (AppState, UserDefaults, String) {
        let suite = "ai.xdive.coordinator-decisions-tests.\(suiteSuffix)"
        let store = try #require(UserDefaults(suiteName: suite))
        store.removePersistentDomain(forName: suite)
        let state = AppState(store: store)
        state.keyIsSaved = { _ in true }
        state.provider = "OpenAI"
        state.model = "gpt-6-luna"
        state.chatgptSignIn = .missing
        state.status = .connected
        state.tasks = []
        state.actors = []
        return (state, store, suite)
    }

    @Test func decodesWrappedAndUnwrappedDecisionsPayloadsAndFiltersResolvedItems() throws {
        // 1. Wrapped daemon shape (`{"ok": true, "decisions": [...]}`)
        let wrappedJSON = """
        {
          "ok": true,
          "decisions": [
            {
              "decision_id": "dec-ship-1",
              "item_id": "item-1",
              "title": "Ship xdive release bundle?",
              "summary": "All 412 Swift tests and Rust checks passed.",
              "made_by": "Neon",
              "worker_id": "worker-alpha",
              "status": "pending",
              "chosen_id": null,
              "source_refs": [
                { "label": "CI Run", "url": "https://example.com/proof/run-42" }
              ],
              "choices": [
                { "id": "approve", "label": "Approve", "kind": "approve", "variant": "primary" },
                { "id": "always_auto_run", "label": "Approve & always auto-run this rule", "kind": "always_auto_run", "variant": "secondary" },
                { "id": "jump_to_worker", "label": "Jump to worker", "kind": "jump_to_worker", "variant": "ghost" },
                { "id": "dismiss", "label": "Dismiss", "kind": "dismiss", "variant": "danger" }
              ]
            },
            {
              "decision_id": "dec-old-done",
              "title": "Already approved step",
              "summary": "Done",
              "status": "resolved",
              "chosen_id": "approve",
              "choices": []
            }
          ]
        }
        """.data(using: .utf8)!

        let wrapped = CoordinatorDecisionCodec.decodePending(from: wrappedJSON)
        #expect(wrapped.count == 1)
        let first = try #require(wrapped.first)
        #expect(first.id == "dec-ship-1")
        #expect(first.title == "Ship xdive release bundle?")
        #expect(first.distinctSummary == "All 412 Swift tests and Rust checks passed.")
        #expect(first.proofURL?.absoluteString == "https://example.com/proof/run-42")
        #expect(first.quickActions.map(\.id) == ["approve", "dismiss"])
        #expect(first.quickActions.map(\.label) == ["Approve", "Dismiss"])

        // 2. Unwrapped bare JSON array with alternate keys (`id`, `question`, `options`)
        let unwrappedJSON = """
        [
          {
            "id": "dec-bare-2",
            "question": "Restart local voice server?",
            "options": ["Approve", "Hold"]
          },
          {
            "id": "dec-bare-closed",
            "title": "Closed item",
            "status": "dismissed"
          }
        ]
        """.data(using: .utf8)!

        let unwrapped = CoordinatorDecisionCodec.decodePending(from: unwrappedJSON)
        #expect(unwrapped.count == 1)
        #expect(unwrapped[0].id == "dec-bare-2")
        #expect(unwrapped[0].title == "Restart local voice server?")
        #expect(unwrapped[0].quickActions.map(\.id) == ["approve", "hold"])
        #expect(unwrapped[0].quickActions.map(\.label) == ["Approve", "Hold"])
    }

    @Test func coordinatorDisplayNameUsesFriendlyNameAndNeverLeaksRawSocketIDs() throws {
        let (state, store, suite) = try makeIsolatedState()
        defer { store.removePersistentDomain(forName: suite) }

        // Default fallback when no live actors yet is clean "Neon"
        #expect(state.coordinatorDisplayName == "Neon")

        // Raw socket / MCP IDs must NEVER appear as the Coordinator name
        state.actors = [
            ActorSeen(id: "present:t3-neon-5bab9ceb", name: "t3-neon-5bab9ceb", voice: nil, working_on: "Coordinating", speaking: false, provider: "antigravity", on_call: true),
            ActorSeen(id: "mcp_3b648ef9", name: "mcp_3b648ef9", voice: nil, working_on: "Listening", speaking: false, provider: nil, on_call: true),
        ]
        #expect(state.coordinatorDisplayName == "Neon")
        #expect(CoordinatorIdentity.sanitizeDisplayName("t3-neon-5bab9ceb") == nil)
        #expect(CoordinatorIdentity.sanitizeDisplayName("mcp_3b648ef9") == nil)
        #expect(CoordinatorIdentity.sanitizeDisplayName("5bab9ceb") == nil)

        // Friendly named live Coordinator actor takes precedence
        state.actors = [
            ActorSeen(id: "present:t3-ada-5bab9ceb", name: "Ada", voice: "af_heart", working_on: "Coordinating swarm", speaking: false, provider: "claude", on_call: true),
            ActorSeen(id: "proc:codex:1", name: "Codex", voice: nil, working_on: "Running tests", speaking: false, provider: "openai", on_call: false),
        ]
        #expect(state.coordinatorDisplayName == "Ada")
    }

    @Test func refreshAndRespondToDecisionUpdateOptimisticallyAndPostToRespondRoute() async throws {
        let (state, store, suite) = try makeIsolatedState()
        defer { store.removePersistentDomain(forName: suite) }
        state.decisionsBaseURLOverride = URL(string: "http://127.0.0.1:8765/")!

        let listBody = """
        {
          "ok": true,
          "decisions": [
            {
              "decision_id": "dec-101",
              "title": "Approve deploy to staging?",
              "summary": "Build green on main",
              "status": "pending",
              "choices": [
                { "id": "approve", "label": "Approve", "kind": "approve", "variant": "primary" },
                { "id": "hold", "label": "Hold", "kind": "hold", "variant": "secondary" }
              ]
            }
          ]
        }
        """.data(using: .utf8)!

        var capturedRequests: [(method: String, path: String, body: [String: Any]?)] = []
        state.decisionsTransport = { req in
            let path = req.url?.path ?? ""
            let method = req.httpMethod ?? "GET"
            let parsedBody = req.httpBody.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
            capturedRequests.append((method, path, parsedBody))
            let http = HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            if method == "GET" {
                return (listBody, http)
            }
            return (#"{"ok":true,"status":"resolved"}"#.data(using: .utf8)!, http)
        }

        // 1. Initial GET /api/decisions populates pendingDecisions
        await state.refreshPendingDecisions()
        #expect(state.pendingDecisions.count == 1)
        #expect(state.pendingDecisions[0].id == "dec-101")
        #expect(capturedRequests.last?.method == "GET")
        #expect(capturedRequests.last?.path == "/api/decisions")

        // 2. Second identical GET causes zero AppState objectWillChange churn
        var changes = 0
        let sub = state.objectWillChange.sink { _ in changes += 1 }
        defer { sub.cancel() }
        await state.refreshPendingDecisions()
        #expect(changes == 0, "identical /api/decisions poll must not trigger redundant SwiftUI updates")

        // 3. respondToDecision removes optimistically and calls POST /api/decisions/{id}/respond
        let ok = await state.respondToDecision(id: "dec-101", choice: "approve")
        #expect(ok == true)
        #expect(state.pendingDecisions.isEmpty)
        let postReq = try #require(capturedRequests.last)
        #expect(postReq.method == "POST")
        #expect(postReq.path == "/api/decisions/dec-101/respond")
        #expect(postReq.body?["decision_id"] as? String == "dec-101")
        #expect(postReq.body?["choice_id"] as? String == "approve")
        #expect(postReq.body?["choice"] as? String == "approve")
    }

    @Test func respondToDecisionFallsBackToFlatRespondRouteAndRollsBackOnServerError() async throws {
        let (state, store, suite) = try makeIsolatedState()
        defer { store.removePersistentDomain(forName: suite) }
        state.decisionsBaseURLOverride = URL(string: "http://127.0.0.1:8765/")!

        let item = CoordinatorDecisionItem(id: "dec-fallback", title: "Merge PR #42?")
        state.pendingDecisions = [item]

        var paths: [String] = []
        state.decisionsTransport = { req in
            let path = req.url?.path ?? ""
            paths.append(path)
            if path == "/api/decisions/dec-fallback/respond" {
                let notFound = HTTPURLResponse(url: req.url!, statusCode: 404, httpVersion: nil, headerFields: nil)!
                return (Data(), notFound)
            }
            let okResp = HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (#"{"ok":true}"#.data(using: .utf8)!, okResp)
        }

        let fallbackOK = await state.respondToDecision(id: "dec-fallback", choice: "approve")
        #expect(fallbackOK == true)
        #expect(paths == ["/api/decisions/dec-fallback/respond", "/api/decisions/respond"])
        #expect(state.pendingDecisions.isEmpty)

        // Server 500 error rolls back optimistic removal so the decision is not silently lost
        state.pendingDecisions = [item]
        state.decisionsTransport = { req in
            let errResp = HTTPURLResponse(url: req.url!, statusCode: 500, httpVersion: nil, headerFields: nil)!
            return (Data(), errResp)
        }
        let failed = await state.respondToDecision(id: "dec-fallback", choice: "approve")
        #expect(failed == false)
        #expect(state.pendingDecisions == [item])
    }

    @Test func popoverRendersFrontAndCenterCoordinatorBarAndInlineDecisionCardCleanly() throws {
        _ = NSApplication.shared
        let (state, store, suite) = try makeIsolatedState()
        defer { store.removePersistentDomain(forName: suite) }

        state.actors = [
            ActorSeen(id: "present:t3-neon-5bab9ceb", name: "Neon", voice: "am_michael", working_on: "Coordinating", speaking: false, provider: "antigravity", on_call: true),
        ]

        // 1. Idle state (no pending decisions): Coordinator bar fits comfortably under 260pt ceiling
        let idleHost = PopoverView(state: state, maximumHeight: 937).makeController()
        idleHost.view.layoutSubtreeIfNeeded()
        #expect(idleHost.preferredContentSize.width == 360)
        #expect(idleHost.preferredContentSize.height <= 260,
                "idle popover with front-and-center Coordinator bar must stay <= 260pt, got \(idleHost.preferredContentSize.height)")

        // 2. Pending decisions state: inline 1-click decision card expands cleanly within maxCompactHeight (420pt)
        state.pendingDecisions = [
            CoordinatorDecisionItem(
                id: "dec-ui-1",
                title: "Send updated build to Jibran?",
                summary: "All tests green and TCC signature intact.",
                choices: [
                    CoordinatorDecisionChoice(id: "approve", label: "Approve", kind: "approve", variant: "primary"),
                    CoordinatorDecisionChoice(id: "hold", label: "Hold", kind: "hold", variant: "secondary"),
                ],
                proofURL: URL(string: "https://example.com/proof")
            ),
            CoordinatorDecisionItem(
                id: "dec-ui-2",
                title: "Clean up scratch directory?"
            ),
        ]

        let pendingHost = PopoverView(state: state, maximumHeight: 937).makeController()
        pendingHost.view.layoutSubtreeIfNeeded()
        #expect(pendingHost.preferredContentSize.width == 360)
        #expect(pendingHost.preferredContentSize.height > idleHost.preferredContentSize.height + 40,
                "inline decision card should render visibly inside PopoverView")
        #expect(pendingHost.preferredContentSize.height <= PopoverView.maxCompactHeight,
                "popover with pending decision card must stay <= 420pt, got \(pendingHost.preferredContentSize.height)")

        // Render pixel proof in both dark and light appearances at exact 360pt @2x (720px)
        for (scheme, appearanceName) in [(ColorScheme.dark, NSAppearance.Name.darkAqua), (ColorScheme.light, NSAppearance.Name.aqua)] {
            let appearance = try #require(NSAppearance(named: appearanceName))
            let view = PopoverView(state: state, showArrow: true, arrowOffsetX: 180)
                .environment(\.colorScheme, scheme)
                .environment(\.popoverShotStatic, true)
                .environment(\.livingAvatarStatic, true)
            let renderer = ImageRenderer(content: view)
            renderer.scale = 2
            var rendered: CGImage?
            appearance.performAsCurrentDrawingAppearance {
                rendered = renderer.cgImage
            }
            let image = try #require(rendered, "PopoverView with pending decision failed to render in \(scheme) mode")
            #expect(image.width == 720, "expected 360pt @2x = 720px, got \(image.width)")
            #expect(image.height > 400, "expected Coordinator + decision card height @2x, got \(image.height)")
        }
    }

    @Test func menuBarStatusIconStaysPureXWithZeroDotsWhenDecisionsWait() throws {
        let activity = MenuBarActivity(label: .idle, microphoneOpen: false)
        #expect(StatusIcon.hasPendingIndicator(pendingDecisionsCount: 0) == false)
        #expect(StatusIcon.hasPendingIndicator(pendingDecisionsCount: 2) == false)
        #expect(StatusIcon.pendingTooltip(coordinatorName: "Neon", pendingCount: 1) == "Neon: 1 decision ready to review.")
        #expect(StatusIcon.pendingTooltip(coordinatorName: "Neon", pendingCount: 3) == "Neon: 3 decisions ready to review.")

        let idleImg = StatusIcon.image(activity: activity, status: .connected, pendingDecisionsCount: 0)
        let pendingImg = StatusIcon.image(activity: activity, status: .connected, pendingDecisionsCount: 2)
        #expect(idleImg.isTemplate == true)
        #expect(pendingImg.isTemplate == true)
        #expect(idleImg.tiffRepresentation == pendingImg.tiffRepresentation,
                "menu-bar X icon must never draw a dot of any color")
    }
}
