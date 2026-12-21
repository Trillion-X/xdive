import Foundation
import Testing
@testable import XdiveClient
@testable import XdiveCore

@Suite struct AXVerificationTests {
    @Test func snapshotMatchesExpectedTextCaseInsensitivelyAndRespectsRole() {
        let nodes: [(role: String, title: String?, label: String?, value: String?)] = [
            (role: "AXWindow", title: "Composer", label: nil, value: nil),
            (role: "AXButton", title: "Publish Draft", label: "Publish button", value: nil),
            (role: "AXStaticText", title: nil, label: nil, value: "Saved cleanly at 15:20"),
        ]

        let hit = AXTextVerifier.matchSnapshot(expectedText: "saved cleanly", nodes: nodes)
        #expect(hit.verified == true)
        #expect(hit.matchedText == "Saved cleanly at 15:20")
        #expect(hit.matchedRole == "AXStaticText")
        #expect(hit.elapsedMs < 2.0)

        let roleHit = AXTextVerifier.matchSnapshot(
            expectedText: "publish",
            expectedRole: "button",
            nodes: nodes
        )
        #expect(roleHit.verified == true)
        #expect(roleHit.matchedText == "Publish Draft")
        #expect(roleHit.matchedRole == "AXButton")

        let roleMiss = AXTextVerifier.matchSnapshot(
            expectedText: "publish",
            expectedRole: "AXStaticText",
            nodes: nodes
        )
        #expect(roleMiss.verified == false)
        #expect(roleMiss.matchedText == nil)
    }

    @Test func clientSessionExtractsVerifySpecAndEmbedsResultFields() {
        let payload: JSONValue = .object([
            "cmds": .array([
                .object([
                    "cmd_id": .string("c_001"),
                    "line": .string("click 100 200"),
                    "expected_text": .string("Order Confirmed"),
                    "expected_role": .string("AXStaticText"),
                    "verify_timeout_ms": .number(1500),
                ]),
                .object([
                    "cmd_id": .string("c_002"),
                    "line": .string("click 200 300"),
                ]),
            ]),
        ])

        let extracted = ClientSession.extractVerifyRequests(from: payload)
        #expect(extracted.count == 1)
        let spec = extracted["c_001"]
        #expect(spec?.expectedText == "Order Confirmed")
        #expect(spec?.expectedRole == "AXStaticText")
        #expect(spec?.timeoutMs == 1500)

        let session = ClientSession(config: SessionConfig())
        let cmd = WireCommand(cmdID: "c_001", line: "click 100 200", frameSeq: 1, mode: "background")
        let out = ExecOutcome(ok: true, via: "ax", postedAt: 1.0)
        let verification = ClientSession.runPostActionVerification(
            out: out,
            request: spec,
            targetApp: nil,
            bound: nil,
            customVerifier: { req in
                AXVerificationResult(
                    verified: req.expectedText == "Order Confirmed",
                    matchedText: "Order Confirmed #42",
                    matchedRole: "AXStaticText",
                    elapsedMs: 0.45,
                    nodesChecked: 3
                )
            }
        )
        #expect(verification?.verified == true)
        #expect(verification?.matchedText == "Order Confirmed #42")

        let res = session.commandResult(cmd, out, verification: verification)
        if case .object(let obs) = res.observed {
            #expect(obs["verified"] == JSONValue.bool(true))
            #expect(obs["matched_text"] == JSONValue.string("Order Confirmed #42"))
        } else {
            Issue.record("expected observed JSON object with verified and matched_text")
        }
    }
}
