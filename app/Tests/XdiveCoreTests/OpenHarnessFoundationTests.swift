import Foundation
import Testing
@testable import XdiveCore

@Suite struct OpenHarnessFoundationTests {
    @Test func actorSeenDecodesNewFieldsAndStaysBackwardCompatible() throws {
        let fullJSON = #"""
        {
            "id": "agy:7540c7ed",
            "name": "Emma",
            "voice": "af_heart",
            "working_on": "Checking BOM",
            "speaking": false,
            "provider": "antigravity",
            "on_call": true,
            "harness_kind": "turn",
            "session_title": "Trillion's Custom AI Computer Hardware",
            "canonical_key": "t3:5bab9ceb-dec0-49e4-a93e-5c4e1a7ece1d",
            "lifecycle": "idle_ready",
            "idle_s": 360.5,
            "session_id": "7540c7ed-33d6-49d5-afe5-806169cb5839",
            "cwd": "/Users/brianakhtar/dev/xdive",
            "harness_id": "t3-code",
            "window_title": "xdive — T3 Code",
            "capabilities": ["mcp_attach", "turn_prompt"],
            "has_stream_slot": false
        }
        """#
        let decoded = try JSONDecoder().decode(ActorSeen.self, from: Data(fullJSON.utf8))
        #expect(decoded.sessionTitle == "Trillion's Custom AI Computer Hardware")
        #expect(decoded.canonicalKey == "t3:5bab9ceb-dec0-49e4-a93e-5c4e1a7ece1d")
        #expect(decoded.lifecycle == "idle_ready")
        #expect(decoded.idleSeconds == 360.5)
        #expect(decoded.sessionId == "7540c7ed-33d6-49d5-afe5-806169cb5839")
        #expect(decoded.cwd == "/Users/brianakhtar/dev/xdive")
        #expect(decoded.harnessId == "t3-code")
        #expect(decoded.windowTitle == "xdive — T3 Code")
        #expect(decoded.capabilities == ["mcp_attach", "turn_prompt"])
        #expect(decoded.hasStreamSlot == false)

        let minimalJSON = #"{"id":"a1","name":"Ada","speaking":false}"#
        let minimal = try JSONDecoder().decode(ActorSeen.self, from: Data(minimalJSON.utf8))
        #expect(minimal.sessionTitle == nil)
        #expect(minimal.canonicalKey == nil)
        #expect(minimal.lifecycle == nil)
        #expect(minimal.idleSeconds == nil)
        #expect(minimal.sessionId == nil)
        #expect(minimal.cwd == nil)
        #expect(minimal.harnessId == nil)
        #expect(minimal.windowTitle == nil)
        #expect(minimal.capabilities == nil)
        #expect(minimal.hasStreamSlot == nil)
    }

    @Test func installedHarnessItemAndOpenInResultDecodeCleanly() throws {
        let harnessJSON = #"""
        {
            "id": "codex",
            "name": "Codex",
            "provider": "openai",
            "category": "cli",
            "launch_kind": "app",
            "is_host": true,
            "is_favorite": true,
            "open_precision": "exact_thread",
            "bundle_id": "com.openai.codex"
        }
        """#
        let item = try JSONDecoder().decode(InstalledHarnessItem.self, from: Data(harnessJSON.utf8))
        #expect(item.isFavorite == true)
        #expect(item.openPrecision == "exact_thread")
        #expect(item.bundleId == "com.openai.codex")

        let legacyItem = InstalledHarnessItem(id: "zed", name: "Zed", provider: "zed")
        #expect(legacyItem.isFavorite == false)
        #expect(legacyItem.openPrecision == nil)
        #expect(legacyItem.bundleId == nil)

        let openResultJSON = #"""
        {
            "ok": true,
            "executed": true,
            "step_kind": "url_open",
            "precision": "exact_thread",
            "resolved_url": "codex://threads/01a0",
            "window_focus_hint": {
                "bundle_ids": ["com.openai.codex"],
                "title_contains_any": ["xdive", "Codex"]
            },
            "clipboard_fallback": {
                "value": "01a0",
                "label": "thread ID"
            },
            "toast": "Opened Codex thread",
            "error": null
        }
        """#
        let openResult = try JSONDecoder().decode(ActorOpenInResult.self, from: Data(openResultJSON.utf8))
        #expect(openResult.ok == true)
        #expect(openResult.stepKind == "url_open")
        #expect(openResult.precision == "exact_thread")
        #expect(openResult.windowFocusHint == WindowFocusHint(bundleIDs: ["com.openai.codex"], titleContainsAny: ["xdive", "Codex"]))
        #expect(openResult.clipboardFallback == ClipboardFallback(value: "01a0", label: "thread ID"))
        #expect(openResult.toast == "Opened Codex thread")
        #expect(openResult.error == nil)
    }

    @Test func actorCapabilitiesSupportsUnseenOpenDataStreamingPeerAndRejectsTurnOnlyPeer() throws {
        // Unseen future harness kind declaring telemetry_stream capability via open DATA.
        let unseenStreaming = ActorSeen(
            id: "peer:future-v9",
            name: "Nova",
            voice: nil,
            working_on: "Streaming telemetry",
            speaking: false,
            provider: "unseen-vendor-x",
            harnessKind: "continuous-reactive-v9",
            modalities: ["neural-bci"],
            capabilities: ["telemetry_stream"],
            hasStreamSlot: false
        )
        #expect(ActorCapabilities.supportsLiveStream(unseenStreaming) == true)

        // Turn-based peer (even from a known vendor name like "openai") must NOT be misclassified as live-streaming.
        let turnOnly = ActorSeen(
            id: "peer:codex-cli",
            name: "Codex",
            voice: "am_adam",
            working_on: "Editing Rust",
            speaking: false,
            provider: "openai",
            harnessKind: "turn",
            modalities: ["text"],
            capabilities: ["cli_exec", "mailbox"],
            hasStreamSlot: false
        )
        #expect(ActorCapabilities.supportsLiveStream(turnOnly) == false)

        // Active stream slot overrides empty capabilities cleanly.
        let slotActor = ActorSeen(
            id: "peer:slot",
            name: "Echo",
            voice: nil,
            working_on: nil,
            speaking: false,
            hasStreamSlot: true
        )
        #expect(ActorCapabilities.supportsLiveStream(slotActor) == true)

        // Custom policy decoded from JSON drives classification without code changes.
        let policyJSON = #"""
        {
            "schema_version": 1,
            "live_stream_capability_predicates": {
                "capabilities_any": ["quantum_pipe"],
                "modalities_any": ["haptic_stream"],
                "harness_kinds_any": ["continuous-reactive-v9"]
            }
        }
        """#
        let customPolicy = try JSONDecoder().decode(ModalityRoutingPolicy.self, from: Data(policyJSON.utf8))
        let kindOnlyActor = ActorSeen(
            id: "peer:custom",
            name: "Pulse",
            voice: nil,
            working_on: nil,
            speaking: false,
            harnessKind: "continuous-reactive-v9"
        )
        #expect(ActorCapabilities.supportsLiveStream(kindOnlyActor, policy: customPolicy) == true)
        #expect(ActorCapabilities.supportsLiveStream(turnOnly, policy: customPolicy) == false)
    }

    @Test func openTargetAcceptsDataDeclaredCustomSchemesAndRejectsUnsafeSchemes() throws {
        // Default call (no allowedSchemes) keeps strict http/https/mailto policy.
        #expect(throws: OpenTarget.LinkError.scheme) {
            _ = try OpenTarget.linkURL("codex://threads/abc-123")
        }

        // DATA-declared custom harness schemes are accepted cleanly.
        let allowed: Set<String> = ["codex", "t3code", "cursor", "unseen-harness-v9"]
        let codexURL = try OpenTarget.linkURL("codex://threads/01a07f1e-a9c9", allowedSchemes: allowed)
        #expect(codexURL?.scheme == "codex")
        #expect(codexURL?.absoluteString == "codex://threads/01a07f1e-a9c9")

        let unseenURL = try OpenTarget.linkURL(
            "unseen-harness-v9://workspace/xdive?thread=42",
            allowedSchemes: allowed
        )
        #expect(unseenURL?.scheme == "unseen-harness-v9")

        // Registered-handler verification accepts when handler exists and rejects when nil.
        let fakeApp = URL(fileURLWithPath: "/Applications/UnseenHarness.app")
        let verified = try OpenTarget.linkURL(
            "t3code://app/threads/env1/thr1",
            allowedSchemes: allowed,
            verifyRegisteredHandler: { _ in fakeApp }
        )
        #expect(verified?.scheme == "t3code")

        #expect(throws: OpenTarget.LinkError.scheme) {
            _ = try OpenTarget.linkURL(
                "t3code://app/threads/env1/thr1",
                allowedSchemes: allowed,
                verifyRegisteredHandler: { _ in nil }
            )
        }

        // Unsafe schemes are ALWAYS refused even if caller passes them in allowedSchemes or supplies a handler.
        let unsafeURLs = [
            "file:///etc/passwd",
            "FILE:///Applications/Calculator.app",
            "javascript:alert(1)",
            "JavaScript:void(0)",
            "data:text/html,<script>alert(1)</script>",
            "vbscript:msgbox(1)",
            "ssh://user@example.com",
            "applescript://com.apple.scripteditor",
        ]
        let permissiveAllowed: Set<String> = ["file", "javascript", "data", "vbscript", "ssh", "applescript"]
        for bad in unsafeURLs {
            #expect(throws: OpenTarget.LinkError.scheme, "Unsafe scheme must be refused: \(bad)") {
                _ = try OpenTarget.linkURL(bad, allowedSchemes: permissiveAllowed, verifyRegisteredHandler: { _ in fakeApp })
            }
        }
    }
}
