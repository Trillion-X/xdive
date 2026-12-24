import CryptoKit
import Foundation
import Testing
@testable import XdiveRoomKit

// Signed by the page's own code: the first one in test/fixtures/person-signatures.json in
// tools/share-live-screens-and-surfaces. That file's second one was signed here, and the page's tests read it.
private let pageKey = "BN6mT3dPtnbAv3kwliyiGiuxy7BUuADyxoUgbKjcDEmzNfpW5ypG4ZsJk0A_7s_5C0vqT-hcY2VfZjj5xQ-XF5A"
private let pageFingerprint = "EzB7iS9YA-oP4ZohenEPB_a3Luym5js6caJg8dPvVCA"
private let pageSignature = "6or-RXUKAS1DciSV02Gzds2aR68daTbnmXgfV0w2wegxNX4Ynarn06NQzbU_uKC9xDc75ALQjfrpWyabv-8uHQ"
private let about = ["room/\"1\"", "Zoë 🎈\n", ""]

@Suite struct RoomPersonKeyTests {
    @Test func theMacReadsWhatThePageSigned() {
        #expect(RoomPersonProof.fingerprint(of: pageKey) == pageFingerprint)
        #expect(RoomPersonProof.signed(by: pageKey, "words", about, signature: pageSignature))
        #expect(!RoomPersonProof.signed(by: pageKey, "other", about, signature: pageSignature))
        #expect(!RoomPersonProof.signed(by: pageKey, "words", about.reversed(), signature: pageSignature))
    }

    @Test(.enabled(if: SecureEnclave.isAvailable)) func aSavedKeyIsTheSamePerson() throws {
        let (host, guest) = (try RoomPersonKey(), try RoomPersonKey())
        let later = try RoomPersonKey(saved: host.saved)
        #expect(later.publicKey == host.publicKey)
        #expect(guest.publicKey != host.publicKey)
        let real = try later.signConnection(roomID: "room-1", sdpSig: "sig-1")
        let forged = try guest.signConnection(roomID: "room-1", sdpSig: "sig-1")
        #expect(RoomPersonProof.connectionSigned(by: host.publicKey, roomID: "room-1", sdpSig: "sig-1", signature: real))
        #expect(!RoomPersonProof.connectionSigned(by: host.publicKey, roomID: "room-1", sdpSig: "sig-1", signature: forged))
        #expect(!RoomPersonProof.connectionSigned(by: host.publicKey, roomID: "room-2", sdpSig: "sig-1", signature: real))
    }

    @Test func badInputIsANo() {
        for bad in ["", "!!", "AAAA", String(pageKey.prefix(80)), pageSignature + "AA"] {
            #expect(!RoomPersonProof.signed(by: bad, "words", about, signature: pageSignature))
            #expect(!RoomPersonProof.signed(by: pageKey, "words", about, signature: bad))
            #expect(RoomPersonProof.fingerprint(of: bad) == nil)
        }
    }
}
