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

    @Test func aQuestionFollowsItsChatAcrossConnections() {
        let chat = ActorSeen(id: "new", name: "Moon", voice: nil, working_on: nil, speaking: false,
                             canonicalKey: "chat:key", sessionId: "session", connections: ["old", "new"])
        var other = ActorSeen(id: "other", name: "Sun", voice: nil, working_on: nil, speaking: false)
        for key in ["old", "session", "chat:key"] {
            let question = CoordinatorDecisionItem(id: "q", title: "Ready?", madeBy: key, actorName: "Sun")
            #expect(question.asker(in: [other, chat])?.id == "new")
        }
        other.name = chat.name
        let question = CoordinatorDecisionItem(id: "q", title: "Ready?", actorName: "Moon")
        #expect(question.asker(in: [other, chat]) == nil)
        #expect(question.asker(in: [chat])?.id == "new")
    }

    @Test func decisionPeerNameUsesMatchedActorOrGenericFallbackNeverCoordinator() throws {
        let actors = [
            ActorSeen(id: "agy:install-fresh", name: "Install Fresh", voice: nil, working_on: "Reviewing", speaking: false, provider: "antigravity", on_call: true),
            ActorSeen(id: "claude:1", name: "Claude Code", voice: nil, working_on: "Testing", speaking: false, provider: "claude", on_call: true),
        ]
        let matched = CoordinatorDecisionItem(id: "d1", title: "Run build?", madeBy: "agy:install-fresh")
        #expect(matched.peerName(matching: actors) == "Install Fresh")

        let explicit = CoordinatorDecisionItem(id: "d2", title: "Ship?", actorName: "Alec")
        #expect(explicit.peerName(matching: actors) == "Alec")

        let coord = CoordinatorDecisionItem(id: "d3", title: "Continue?", madeBy: "coordinator:local", actorName: "Coordinator")
        #expect(coord.peerName(matching: actors) == "A peer")
    }

    @Test func aQuestionIsReadOnceAndAnsweredOverTheSocket() async throws {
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

        // 3. An answer takes the question away at once and goes over the socket, not over the web address
        let requestsBefore = capturedRequests.count
        var asked: [[String: Any]] = []
        state.controlSocketSend = { _, payload, _ in
            asked.append(payload)
            return ["value": ["ok": true]]
        }
        let ok = await state.respondToDecision(id: "dec-101", choice: "approve")
        #expect(ok == true)
        #expect(state.pendingDecisions.isEmpty)
        #expect(asked.count == 1)
        #expect(asked.first?["op"] as? String == "decision_respond")
        #expect(asked.first?["decision_id"] as? String == "dec-101")
        #expect(asked.first?["choice_id"] as? String == "approve")
        #expect(capturedRequests.count == requestsBefore)
    }

    /// An AI wrote the card, so a number on it says nothing about which question the person saw.
    @Test func aPressOnACardGoesToTheServiceAsThatCard() async throws {
        let (state, store, suite) = try makeIsolatedState()
        defer { store.removePersistentDomain(forName: suite) }
        state.decisionsTransport = { _ in throw URLError(.cannotConnectToHost) }
        let asked = AsyncStream<[String: String]>.makeStream()
        state.controlSocketSend = { _, payload, _ in
            if payload["op"] as? String == "decision_respond" { asked.continuation.yield(payload.compactMapValues { $0 as? String }) }
            return ["value": ["ok": true]]
        }
        let pressed = try #require(state.overlay.screenLayer.onBridgeEvent)
        pressed("decision:respond", ["decision_id": "knock:1", "choice_id": "accept"])  // no card, so no answer
        pressed("decision:respond", ["item_id": "card:day", "decision_id": "knock:1", "choice_id": "accept"])
        var sent = asked.stream.makeAsyncIterator()
        #expect(await sent.next() == ["op": "decision_respond", "card": "card:day", "choice_id": "accept", "modality": "click", "actor": "actor:local"])
    }

    @Test func aQuestionComesBackWhenTheServiceDidNotTakeTheAnswer() async throws {
        let (state, store, suite) = try makeIsolatedState()
        defer { store.removePersistentDomain(forName: suite) }
        let item = CoordinatorDecisionItem(id: "dec-refused", title: "Merge PR #42?")

        state.pendingDecisions = [item]
        state.controlSocketSend = { _, _, _ in throw BrainControlSocketError.serverError("Only the person can answer a question.") }
        #expect(await state.respondToDecision(id: "dec-refused", choice: "approve") == false)
        #expect(state.pendingDecisions == [item])

        // Another one that was answered meanwhile stays away, and a new one stays.
        let (other, new) = (CoordinatorDecisionItem(id: "dec-other", title: "Lunch?"), CoordinatorDecisionItem(id: "dec-new", title: "Tea?"))
        state.pendingDecisions = [other, item]
        state.controlSocketSend = { _, _, _ in
            await MainActor.run { state.pendingDecisions = [new] }
            throw URLError(.cannotConnectToHost)
        }
        #expect(await state.respondToDecision(id: "dec-refused", choice: "approve") == false)
        #expect(state.pendingDecisions == [new, item])
    }

    @Test func popoverRendersEqualPeersAndPeerAttributedDecisionCardCleanly() throws {
        _ = NSApplication.shared
        let (state, store, suite) = try makeIsolatedState()
        defer { store.removePersistentDomain(forName: suite) }

        // 1. Nobody is here: one row of AIs to add, one that says how another comes, and no more
        let emptyHost = PopoverView(state: state, maximumHeight: 937).makeController()
        emptyHost.view.layoutSubtreeIfNeeded()
        #expect(emptyHost.preferredContentSize.width == 548)
        #expect(emptyHost.preferredContentSize.height <= 320,
                "0-peer popover must stay <= 320pt, got \(emptyHost.preferredContentSize.height)")

        // 2. 1-peer + pending peer-attributed decision card expands cleanly within maxCompactHeight (420pt)
        state.actors = [
            ActorSeen(id: "agy:install-fresh", name: "Install Fresh", voice: nil, working_on: "Reviewing", speaking: false, provider: "antigravity", on_call: true),
        ]
        let quietHost = PopoverView(state: state, maximumHeight: 937).makeController()
        quietHost.view.layoutSubtreeIfNeeded()
        state.pendingDecisions = [
            CoordinatorDecisionItem(
                id: "dec-ui-1",
                title: "Send updated build to Jibran?",
                summary: "All tests green and TCC signature intact.",
                madeBy: "agy:install-fresh",
                choices: [
                    CoordinatorDecisionChoice(id: "approve", label: "Approve", kind: "approve", variant: "primary"),
                    CoordinatorDecisionChoice(id: "hold", label: "Hold", kind: "hold", variant: "secondary"),
                ],
                proofURL: URL(string: "https://example.com/proof")
            ),
        ]

        let pendingHost = PopoverView(state: state, maximumHeight: 937).makeController()
        pendingHost.view.layoutSubtreeIfNeeded()
        #expect(pendingHost.preferredContentSize.width == 548)
        #expect(pendingHost.preferredContentSize.height > quietHost.preferredContentSize.height + 40,
                "peer decision card should render visibly inside PopoverView")
        #expect(pendingHost.preferredContentSize.height <= PopoverView.maxCompactHeight,
                "popover with pending decision card must stay <= 420pt, got \(pendingHost.preferredContentSize.height)")
    }

    @Test func menuBarStatusIconStaysPureXWithZeroDotsWhenDecisionsWait() throws {
        let activity = MenuBarActivity(label: .idle, microphoneOpen: false)
        #expect(StatusIcon.hasPendingIndicator(pendingDecisionsCount: 0) == false)
        #expect(StatusIcon.hasPendingIndicator(pendingDecisionsCount: 2) == false)
        #expect(StatusIcon.pendingTooltip(peerName: "Alec", pendingCount: 1) == "Alec: 1 decision ready to review.")
        #expect(StatusIcon.pendingTooltip(peerName: "Alec", pendingCount: 3) == "Alec: 3 decisions ready to review.")

        let idleImg = StatusIcon.image(activity: activity, status: .connected, pendingDecisionsCount: 0)
        let pendingImg = StatusIcon.image(activity: activity, status: .connected, pendingDecisionsCount: 2)
        #expect(idleImg.isTemplate == true)
        #expect(pendingImg.isTemplate == true)
        #expect(idleImg.tiffRepresentation == pendingImg.tiffRepresentation,
                "menu-bar X icon must never draw a dot of any color")
    }

    @Test func popoverResizeBoundsAndPersistenceClampReloadAndKeepCaretAnchored() throws {
        _ = NSApplication.shared
        let (state, store, suite) = try makeIsolatedState(suiteSuffix: "resize-persist")
        defer { store.removePersistentDomain(forName: suite) }

        // Bounds checks: width 480...700, height 260...840
        #expect(PopoverView.clampedWidth(200) == 480)
        #expect(PopoverView.clampedWidth(480) == 480)
        #expect(PopoverView.clampedWidth(560) == 560)
        #expect(PopoverView.clampedWidth(999) == 700)

        #expect(PopoverView.clampedHeight(100) == 260)
        #expect(PopoverView.clampedHeight(260) == 260)
        #expect(PopoverView.clampedHeight(560) == 560)
        #expect(PopoverView.clampedHeight(1200) == 840)
        #expect(PopoverView.clampedHeight(780, screenLimit: 700) == 700)

        // Default before user resize: nil custom dimensions -> 548pt default width
        #expect(state.popoverCustomWidth == nil)
        #expect(state.popoverCustomHeight == nil)
        let defaultView = PopoverView(state: state)
        #expect(defaultView.activeWidth == 548)
        #expect(defaultView.activeCustomHeight == nil)

        // Persist user-resized dimensions and verify fresh AppState reload restores them
        state.setPopoverCustomSize(width: 620, height: 580)
        #expect(state.popoverCustomWidth == 620)
        #expect(state.popoverCustomHeight == 580)

        let reloaded = AppState(store: store)
        #expect(reloaded.popoverCustomWidth == 620)
        #expect(reloaded.popoverCustomHeight == 580)

        let resizedView = PopoverView(state: reloaded, maximumHeight: 900, initialRoomChatExpanded: true)
        #expect(resizedView.activeWidth == 620)
        #expect(resizedView.activeCustomHeight == 580)

        // Caret stays anchored directly beneath the menu-bar icon after resizing wider & taller
        let visible = CGRect(x: 0, y: 60, width: 1512, height: 890)
        let statusIcon = CGRect(x: 1320, y: 950, width: 28, height: 32) // midX = 1334
        let placement = PopoverPlacement.compute(
            bubbleSize: CGSize(width: 620, height: 580),
            buttonFrame: statusIcon,
            visibleFrame: visible
        )
        #expect(placement.bubbleFrame.width == 620)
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
            InlineMentionOption(id: "a", name: "Alec", avatarKey: "Alec", provider: "human", status: .idle, subtitle: "human · live"),
            InlineMentionOption(id: "n", name: "Neon", avatarKey: "Neon", provider: "antigravity", status: .working, subtitle: "Shipping fixes"),
            InlineMentionOption(id: "r", name: "Robbie", avatarKey: "Robbie", provider: "openai", status: .working, subtitle: "Running tests"),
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
        #expect(InlineMentionParser.filter(candidates, query: "").map(\.name) == ["Alec", "Neon", "Robbie"])
        #expect(InlineMentionParser.filter(candidates, query: "ne").map(\.name) == ["Neon"])
        #expect(InlineMentionParser.filter(candidates, query: "human").map(\.name) == ["Alec"])
        #expect(InlineMentionParser.filter(candidates, query: "openai").map(\.name) == ["Robbie"])
        #expect(InlineMentionParser.filter(candidates, query: "zzz").isEmpty)

        // Clean insertion replaces active @query or appends cleanly
        #expect(InlineMentionParser.insert(candidates[1], into: "@ne") == "@Neon ")
        #expect(InlineMentionParser.insert(candidates[2], into: "check with @ro") == "check with @Robbie ")
        #expect(InlineMentionParser.insert(candidates[0], into: "") == "@Alec ")
        #expect(InlineMentionParser.insert(candidates[1], into: "hey") == "hey @Neon ")

        // Trigger insertion
        #expect(InlineMentionParser.insertTrigger(into: "") == "@")
        #expect(InlineMentionParser.insertTrigger(into: "hey") == "hey @")
        #expect(InlineMentionParser.insertTrigger(into: "hey ") == "hey @")
        #expect(InlineMentionParser.insertTrigger(into: "hey @ne") == "hey @ne")
    }
}
