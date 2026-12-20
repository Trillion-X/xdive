import Foundation
import Testing
@testable import XdiveCore

private final class MockBiometricVerifier: BiometricVerifier, @unchecked Sendable {
    private let lock = NSLock()
    private let result: Bool
    private var _reasons: [String] = []

    init(result: Bool) {
        self.result = result
    }

    var reasons: [String] {
        lock.lock()
        defer { lock.unlock() }
        return _reasons
    }

    func verify(reason: String) async -> Bool {
        lock.lock()
        _reasons.append(reason)
        lock.unlock()
        return result
    }
}

@Suite struct BiometricGateTests {
    @Test func confirmationTierParsesTouchIDAndDefaultsToStandard() {
        #expect(ConfirmationTier(rawTier: "touch_id") == .touchID)
        #expect(ConfirmationTier(rawTier: " TOUCH_ID ") == .touchID)
        #expect(ConfirmationTier(rawTier: "standard") == .standard)
        #expect(ConfirmationTier(rawTier: nil) == .standard)
        #expect(ConfirmationTier(rawTier: "unknown") == .standard)
    }

    @Test func standardTierSkipsBiometricPrompt() async {
        let mock = MockBiometricVerifier(result: false)
        let gate = BiometricGate(verifier: mock)
        let ok = await gate.authorize(tier: .standard, summary: "Click search")
        #expect(ok == true)
        #expect(mock.reasons.isEmpty)
    }

    @Test func touchIDTierRequiresBiometricApprovalAndFailsClosedOnDeny() async {
        let allowMock = MockBiometricVerifier(result: true)
        let allowGate = BiometricGate(verifier: allowMock)
        let approved = await allowGate.authorize(tier: .touchID, summary: "Wire $500")
        #expect(approved == true)
        #expect(allowMock.reasons == ["Approve xdive action: Wire $500"])

        let denyMock = MockBiometricVerifier(result: false)
        let denyGate = BiometricGate(verifier: denyMock)
        let denied = await denyGate.authorize(tier: .touchID, summary: "Delete database")
        #expect(denied == false)
        #expect(denyMock.reasons == ["Approve xdive action: Delete database"])
    }

    @Test func verifyRejectsEmptyReason() async {
        let mock = MockBiometricVerifier(result: true)
        let gate = BiometricGate(verifier: mock)
        let ok = await gate.verify(reason: "   ")
        #expect(ok == false)
        #expect(mock.reasons.isEmpty)
    }

    @Test func confirmRequestWireCompatibilityWithOptionalTier() throws {
        let legacyJSON = #"{"confirm_id":"c1","cmd_id":"k1","summary":"Send email","countdown_s":10}"#
        let legacy = try JSONDecoder().decode(ConfirmRequest.self, from: Data(legacyJSON.utf8))
        #expect(legacy.confirmation_tier == nil)
        #expect(ConfirmationTier(rawTier: legacy.confirmation_tier) == .standard)

        let biometricJSON = #"{"confirm_id":"c2","cmd_id":"k2","summary":"Delete file","countdown_s":10,"confirmation_tier":"touch_id"}"#
        let biometric = try JSONDecoder().decode(ConfirmRequest.self, from: Data(biometricJSON.utf8))
        #expect(biometric.confirmation_tier == "touch_id")
        #expect(ConfirmationTier(rawTier: biometric.confirmation_tier) == .touchID)
    }
}
