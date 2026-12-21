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

    @Test func coordinatorDisplayNameUsesCanonicalIdentityAndNeverLeaksRawSocketIDs() throws {
        let (state, store, suite) = try makeIsolatedState()
        defer { store.removePersistentDomain(forName: suite) }

        // Default fallback when no live actors yet is clean "Coordinator" (never hardcoded "Neon")
        #expect(state.coordinatorDisplayName == "Coordinator")

        // Raw socket / MCP IDs must NEVER appear as the Coordinator name
        state.actors = [
            ActorSeen(id: "present:t3-neon-5bab9ceb", name: "t3-neon-5bab9ceb", voice: nil, working_on: "Coordinating", speaking: false, provider: "antigravity", on_call: true),
            ActorSeen(id: "mcp_3b648ef9", name: "mcp_3b648ef9", voice: nil, working_on: "Listening", speaking: false, provider: nil, on_call: true),
        ]
        #expect(state.coordinatorDisplayName == "Coordinator")
        #expect(CoordinatorIdentity.sanitizeDisplayName("t3-neon-5bab9ceb") == nil)
        #expect(CoordinatorIdentity.sanitizeDisplayName("mcp_3b648ef9") == nil)
        #expect(CoordinatorIdentity.sanitizeDisplayName("5bab9ceb") == nil)

        // Friendly named live Coordinator actor takes precedence
        state.actors = [
            ActorSeen(id: "present:t3-ada-5bab9ceb", name: "Ada", voice: "af_heart", working_on: "Coordinating swarm", speaking: false, provider: "claude", on_call: true),
            ActorSeen(id: "proc:codex:1", name: "Codex", voice: nil, working_on: "Running tests", speaking: false, provider: "openai", on_call: false),
        ]
        #expect(state.coordinatorDisplayName == "Ada")

        // Canonical daemon coordinator name locks one consistent identity across Popover, Desk, and Voice
        state.daemonCoordinatorName = "Aria"
        #expect(state.coordinatorDisplayName == "Aria")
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

    @Test func resolvedCoordinatorProviderPrefersQwenModelAndNeverGetsHijackedByAntigravityActor() throws {
        let (state, store, suite) = try makeIsolatedState()
        defer { store.removePersistentDomain(forName: suite) }

        // Connected Antigravity subagent + daemon reporting provider: "antigravity" alongside Qwen4 model
        state.actors = [
            ActorSeen(
                id: "present:t3-neon-5bab9ceb",
                name: "Neon",
                voice: "am_michael",
                working_on: "Coordinating",
                speaking: false,
                provider: "antigravity",
                on_call: true
            ),
        ]
        state.daemonCoordinatorProvider = "antigravity"
        state.daemonCoordinatorModel = "mlx-community/Qwen4-35B-A3B-4bit"

        #expect(state.coordinatorActor?.provider == "antigravity")
        #expect(state.resolvedCoordinatorProvider == "qwen",
                "Qwen4 local model must resolve to 'qwen' even when coordinatorActor & daemon provider report 'antigravity'")

        // Open-DATA model mapping across other providers
        state.daemonCoordinatorModel = "claude-sonnet-4-6"
        #expect(state.resolvedCoordinatorProvider == "claude")

        state.daemonCoordinatorModel = "gpt-5.4"
        #expect(state.resolvedCoordinatorProvider == "openai")

        state.daemonCoordinatorModel = "gemini-2.5-pro"
        #expect(state.resolvedCoordinatorProvider == "gemini")

        // When model is cleared and daemon provider is still hijacked by Antigravity, never return "antigravity"
        state.daemonCoordinatorModel = nil
        state.daemonCoordinatorProvider = "antigravity"
        #expect(state.resolvedCoordinatorProvider != "antigravity")
    }

    @Test func inlineCoordinatorChatExpandsInsidePopoverAndRendersLightAndDark2xProofs() throws {
        _ = NSApplication.shared
        let (state, store, suite) = try makeIsolatedState()
        defer { store.removePersistentDomain(forName: suite) }

        state.daemonCoordinatorName = "Coordinator"
        state.daemonCoordinatorModel = "mlx-community/Qwen4-35B-A3B-4bit"
        state.daemonCoordinatorProvider = "antigravity"
        state.live = true
        state.actors = [
            ActorSeen(id: "present:t3-neon-5bab9ceb", name: "Neon", voice: nil, working_on: "Shipping fixes", speaking: false, provider: "antigravity", on_call: true),
            ActorSeen(id: "worker-codex", name: "Robbie", voice: nil, working_on: "Running tests", speaking: false, provider: "openai", on_call: true),
        ]
        state.coordinatorMessages = [
            CoordinatorChatMessage(
                id: "m1",
                isUser: true,
                senderName: "You",
                text: "What's running across the team right now?",
                partial: false,
                modality: "voice",
                timestamp: Date()
            ),
            CoordinatorChatMessage(
                id: "m2",
                isUser: false,
                senderName: "Coordinator",
                text: "Robbie is running tests and Neon is shipping fixes. Nothing is blocked.",
                partial: false,
                modality: "voice",
                timestamp: Date()
            ),
        ]

        let expandedHost = PopoverView(
            state: state,
            maximumHeight: 937,
            initialCoordinatorChatExpanded: true
        ).makeController()
        expandedHost.view.layoutSubtreeIfNeeded()
        #expect(expandedHost.preferredContentSize.width == 360)
        #expect(expandedHost.preferredContentSize.height <= PopoverView.maxExpandedChatHeight,
                "expanded inline popover chat must stay <= \(PopoverView.maxExpandedChatHeight)pt, got \(expandedHost.preferredContentSize.height)")

        let proofDir = URL(fileURLWithPath: "/tmp/xdive-swarm177-proofs", isDirectory: true)
        try? FileManager.default.createDirectory(at: proofDir, withIntermediateDirectories: true)

        for (scheme, appearanceName, suffix) in [
            (ColorScheme.dark, NSAppearance.Name.darkAqua, "dark"),
            (ColorScheme.light, NSAppearance.Name.aqua, "light"),
        ] {
            let appearance = try #require(NSAppearance(named: appearanceName))
            let view = PopoverView(
                state: state,
                initialCoordinatorChatExpanded: true,
                showArrow: true,
                arrowOffsetX: 180
            )
            .environment(\.colorScheme, scheme)
            .environment(\.popoverShotStatic, true)
            .environment(\.livingAvatarStatic, true)

            let renderer = ImageRenderer(content: view)
            renderer.scale = 2
            var rendered: CGImage?
            appearance.performAsCurrentDrawingAppearance {
                rendered = renderer.cgImage
            }
            let image = try #require(rendered, "Expanded inline popover chat failed to render in \(suffix) mode")
            #expect(image.width == 720)
            #expect(image.height > 500)

            let rep = NSBitmapImageRep(cgImage: image)
            if let png = rep.representation(using: .png, properties: [:]) {
                try? png.write(to: proofDir.appendingPathComponent("popover-inline-chat-\(suffix)-2x.png"))
            }
        }
    }

    @Test func popoverResizeBoundsAndPersistenceClampReloadAndKeepCaretAnchored() throws {
        _ = NSApplication.shared
        let (state, store, suite) = try makeIsolatedState(suiteSuffix: "resize-persist")
        defer { store.removePersistentDomain(forName: suite) }

        // Bounds checks: width 340...640, height 260...840
        #expect(PopoverView.clampedWidth(200) == 340)
        #expect(PopoverView.clampedWidth(340) == 340)
        #expect(PopoverView.clampedWidth(480) == 480)
        #expect(PopoverView.clampedWidth(999) == 640)

        #expect(PopoverView.clampedHeight(100) == 260)
        #expect(PopoverView.clampedHeight(260) == 260)
        #expect(PopoverView.clampedHeight(560) == 560)
        #expect(PopoverView.clampedHeight(1200) == 840)
        #expect(PopoverView.clampedHeight(780, screenLimit: 700) == 700)

        // Default before user resize: nil custom dimensions -> 360pt default width
        #expect(state.popoverCustomWidth == nil)
        #expect(state.popoverCustomHeight == nil)
        let defaultView = PopoverView(state: state)
        #expect(defaultView.activeWidth == 360)
        #expect(defaultView.activeCustomHeight == nil)

        // Persist user-resized dimensions and verify fresh AppState reload restores them
        state.setPopoverCustomSize(width: 460, height: 580)
        #expect(state.popoverCustomWidth == 460)
        #expect(state.popoverCustomHeight == 580)

        let reloaded = AppState(store: store)
        #expect(reloaded.popoverCustomWidth == 460)
        #expect(reloaded.popoverCustomHeight == 580)

        let resizedView = PopoverView(state: reloaded, maximumHeight: 900, initialCoordinatorChatExpanded: true)
        #expect(resizedView.activeWidth == 460)
        #expect(resizedView.activeCustomHeight == 580)

        // Caret stays anchored directly beneath the menu-bar icon after resizing wider & taller
        let visible = CGRect(x: 0, y: 60, width: 1512, height: 890)
        let statusIcon = CGRect(x: 1320, y: 950, width: 28, height: 32) // midX = 1334
        let placement = PopoverPlacement.compute(
            bubbleSize: CGSize(width: 460, height: 580),
            buttonFrame: statusIcon,
            visibleFrame: visible
        )
        #expect(placement.bubbleFrame.width == 460)
        #expect(placement.bubbleFrame.height == 580)
        #expect(placement.bubbleFrame.maxY == 950)
        #expect(abs((placement.bubbleFrame.minX + placement.arrowOffsetX) - statusIcon.midX) < 0.5)

        // Reset restores defaults cleanly
        reloaded.resetPopoverCustomSize()
        #expect(reloaded.popoverCustomWidth == nil)
        #expect(reloaded.popoverCustomHeight == nil)
        #expect(AppState(store: store).popoverCustomWidth == nil)
    }

    @Test func inlineMentionParserDetectsFiltersAndInsertsCleanly() {
        let candidates: [InlineMentionOption] = [
            InlineMentionOption(id: "c", name: "Coordinator", avatarKey: "Coordinator", provider: "qwen", status: .idle, subtitle: "Coordinator", isCoordinator: true),
            InlineMentionOption(id: "n", name: "Neon", avatarKey: "Neon", provider: "antigravity", status: .working, subtitle: "Shipping fixes", isCoordinator: false),
            InlineMentionOption(id: "r", name: "Robbie", avatarKey: "Robbie", provider: "openai", status: .working, subtitle: "Running tests", isCoordinator: false),
        ]

        // Active query detection
        #expect(InlineMentionParser.activeQuery(in: "") == nil)
        #expect(InlineMentionParser.activeQuery(in: "hello") == nil)
        #expect(InlineMentionParser.activeQuery(in: "email@example.com") == nil)
        #expect(InlineMentionParser.activeQuery(in: "@Neon ") == nil)
        #expect(InlineMentionParser.activeQuery(in: "@")?.query == "")
        #expect(InlineMentionParser.activeQuery(in: "@ne")?.query == "ne")
        #expect(InlineMentionParser.activeQuery(in: "ask @rob")?.query == "rob")

        // Case-insensitive filtering with prefix matches first
        #expect(InlineMentionParser.filter(candidates, query: "").map(\.name) == ["Coordinator", "Neon", "Robbie"])
        #expect(InlineMentionParser.filter(candidates, query: "ne").map(\.name) == ["Neon"])
        #expect(InlineMentionParser.filter(candidates, query: "qwen").map(\.name) == ["Coordinator"])
        #expect(InlineMentionParser.filter(candidates, query: "openai").map(\.name) == ["Robbie"])
        #expect(InlineMentionParser.filter(candidates, query: "zzz").isEmpty)

        // Clean insertion replaces active @query or appends cleanly
        #expect(InlineMentionParser.insert(candidates[1], into: "@ne") == "@Neon ")
        #expect(InlineMentionParser.insert(candidates[2], into: "check with @ro") == "check with @Robbie ")
        #expect(InlineMentionParser.insert(candidates[0], into: "") == "@Coordinator ")
        #expect(InlineMentionParser.insert(candidates[1], into: "hey") == "hey @Neon ")

        // Trigger insertion
        #expect(InlineMentionParser.insertTrigger(into: "") == "@")
        #expect(InlineMentionParser.insertTrigger(into: "hey") == "hey @")
        #expect(InlineMentionParser.insertTrigger(into: "hey ") == "hey @")
        #expect(InlineMentionParser.insertTrigger(into: "hey @ne") == "hey @ne")
    }

    @Test func popoverHasNoCoordinatorPopOutButtonAndRendersSwarm182LightAndDark2xProofs() throws {
        _ = NSApplication.shared
        let (state, store, suite) = try makeIsolatedState(suiteSuffix: "swarm182-proofs")
        defer { store.removePersistentDomain(forName: suite) }

        // Verify PopoverView has no pop-out button in source (only inline Coordinator Chat)
        let popoverSourceURL = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Sources/XdiveApp/PopoverView.swift")
        let popoverSource = try String(contentsOf: popoverSourceURL, encoding: .utf8)
        #expect(!popoverSource.contains("Pop out Coordinator Desk"), "PopoverView must NOT have a pop-out button")
        #expect(!popoverSource.contains("onOpenCoordinatorDesk"), "PopoverView must NOT invoke a separate Coordinator Desk window")

        state.daemonCoordinatorName = "Coordinator"
        state.daemonCoordinatorModel = "mlx-community/Qwen4-35B-A3B-4bit"
        state.daemonCoordinatorProvider = "antigravity"
        state.actors = [
            ActorSeen(id: "present:t3-neon-5bab9ceb", name: "Neon", voice: nil, working_on: "Shipping fixes", speaking: false, provider: "antigravity", on_call: true),
            ActorSeen(id: "worker-codex", name: "Robbie", voice: nil, working_on: "Running tests", speaking: false, provider: "openai", on_call: true),
        ]
        state.coordinatorMessages = [
            CoordinatorChatMessage(
                id: "m1",
                isUser: true,
                senderName: "You",
                text: "What's running across the team right now?",
                partial: false,
                modality: "voice",
                timestamp: Date()
            ),
            CoordinatorChatMessage(
                id: "m2",
                isUser: false,
                senderName: "Coordinator",
                text: "Robbie is running tests and Neon is shipping fixes. Nothing is blocked.",
                partial: false,
                modality: "voice",
                timestamp: Date()
            ),
        ]

        let proofDir = URL(fileURLWithPath: "/tmp/xdive-swarm182-proofs", isDirectory: true)
        try FileManager.default.createDirectory(at: proofDir, withIntermediateDirectories: true)

        // 1. Voice-ACTIVE state: [✕] Cancel — Threads wavelength prism ribbon — RED [■] Stop INSIDE composer
        //    + Coordinator showing BOTH overlapping circles (Avatar + Qwen purple logo)!
        state.live = true
        for (scheme, appearanceName, suffix) in [
            (ColorScheme.light, NSAppearance.Name.aqua, "light"),
            (ColorScheme.dark, NSAppearance.Name.darkAqua, "dark"),
        ] {
            let appearance = try #require(NSAppearance(named: appearanceName))
            let view = PopoverView(
                state: state,
                initialCoordinatorChatExpanded: true,
                showArrow: true,
                arrowOffsetX: 180
            )
            .environment(\.colorScheme, scheme)
            .environment(\.popoverShotStatic, true)
            .environment(\.livingAvatarStatic, true)

            let renderer = ImageRenderer(content: view)
            renderer.scale = 2
            var rendered: CGImage?
            appearance.performAsCurrentDrawingAppearance {
                rendered = renderer.cgImage
            }
            let image = try #require(rendered, "Voice-active popover failed to render in \(suffix)")
            #expect(image.width == 720)
            #expect(image.height > 480)

            let rep = NSBitmapImageRep(cgImage: image)
            let png = try #require(rep.representation(using: .png, properties: [:]))
            try png.write(to: proofDir.appendingPathComponent("popover-inline-chat-voice-active-\(suffix)-2x.png"))

            // Pixel proof: verify RED-accented Stop button container/glyph in bottom-right of composer
            var redStopPixels = 0
            let stopRegionMinX = Int(Double(image.width) * 0.75)
            let stopRegionMaxX = Int(Double(image.width) * 0.94)
            let stopRegionMinY = Int(Double(image.height) * 0.65)
            let stopRegionMaxY = Int(Double(image.height) * 0.90)
            for y in stopRegionMinY..<stopRegionMaxY {
                for x in stopRegionMinX..<stopRegionMaxX {
                    if let c = rep.colorAt(x: x, y: y)?.usingColorSpace(.sRGB),
                       c.redComponent > 0.55,
                       c.redComponent - c.greenComponent > 0.22,
                       c.redComponent - c.blueComponent > 0.22 {
                        redStopPixels += 1
                    }
                }
            }
            #expect(redStopPixels >= 20, "expected RED-accented Stop button pixels in voice-active \(suffix) proof, found \(redStopPixels)")
        }

        // 2. Voice-IDLE state with native Screen Look @mention picker open above the composer!
        state.live = false
        state.listening = false
        for (scheme, appearanceName, suffix) in [
            (ColorScheme.light, NSAppearance.Name.aqua, "light"),
            (ColorScheme.dark, NSAppearance.Name.darkAqua, "dark"),
        ] {
            let appearance = try #require(NSAppearance(named: appearanceName))
            let view = PopoverView(
                state: state,
                initialCoordinatorChatExpanded: true,
                initialMentionPickerOpen: true,
                initialInlineChatDraft: "@",
                showArrow: true,
                arrowOffsetX: 180
            )
            .environment(\.colorScheme, scheme)
            .environment(\.popoverShotStatic, true)
            .environment(\.livingAvatarStatic, true)

            let renderer = ImageRenderer(content: view)
            renderer.scale = 2
            var rendered: CGImage?
            appearance.performAsCurrentDrawingAppearance {
                rendered = renderer.cgImage
            }
            let image = try #require(rendered, "Idle @mention popover failed to render in \(suffix)")
            #expect(image.width == 720)
            #expect(image.height > 620)

            let rep = NSBitmapImageRep(cgImage: image)
            let png = try #require(rep.representation(using: .png, properties: [:]))
            try png.write(to: proofDir.appendingPathComponent("popover-inline-chat-idle-mention-\(suffix)-2x.png"))
        }

        // 3. Resized wider & taller proof (460 × 580 @2x = 920 × 1160px)
        state.live = true
        let darkApp = try #require(NSAppearance(named: .darkAqua))
        let resizedView = PopoverView(
            state: state,
            initialCoordinatorChatExpanded: true,
            preferredWidth: 460,
            preferredHeight: 580,
            showArrow: true,
            arrowOffsetX: 230
        )
        .environment(\.colorScheme, .dark)
        .environment(\.popoverShotStatic, true)
        .environment(\.livingAvatarStatic, true)
        let resizedRenderer = ImageRenderer(content: resizedView)
        resizedRenderer.scale = 2
        var resizedCG: CGImage?
        darkApp.performAsCurrentDrawingAppearance {
            resizedCG = resizedRenderer.cgImage
        }
        let resizedImage = try #require(resizedCG)
        #expect(resizedImage.width == 920)
        #expect(resizedImage.height == 1160)
        let resizedRep = NSBitmapImageRep(cgImage: resizedImage)
        let resizedPNG = try #require(resizedRep.representation(using: .png, properties: [:]))
        try resizedPNG.write(to: proofDir.appendingPathComponent("popover-inline-chat-resized-dark-2x.png"))
    }
}
