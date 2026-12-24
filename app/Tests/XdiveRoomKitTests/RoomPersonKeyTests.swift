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

    @Test(.enabled(if: SecureEnclave.isAvailable)) func thisMacKeepsOneKeyInItsFile() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID())/room-person-key.json")
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        let first = try RoomPersonKey.kept(in: file)
        #expect(try RoomPersonKey.kept(in: file).publicKey == first.publicKey)
        let row = try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: String]
        #expect(row?["fingerprint"] == RoomPersonProof.fingerprint(of: first.publicKey), "the service puts this in links")
    }

    @Test(.enabled(if: SecureEnclave.isAvailable)) func eachHostMeetsAnotherKeyOfThisPerson() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("guest-keys-\(UUID())")
        defer { try? FileManager.default.removeItem(at: folder) }
        let (ana, ben) = (RoomFragmentLink.base64URLEncode(Data(repeating: 1, count: 32)), RoomFragmentLink.base64URLEncode(Data(repeating: 2, count: 32)))
        let first = try #require(try RoomPersonKey.kept(for: ana, in: folder))
        #expect(try RoomPersonKey.kept(for: ana, in: folder)?.publicKey == first.publicKey)
        #expect(try RoomPersonKey.kept(for: ben, in: folder)?.publicKey != first.publicKey)
        // A link cannot choose where a file goes.
        #expect(try RoomPersonKey.kept(for: "../../elsewhere", in: folder) == nil)
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).count == 2)
    }

    @Test(.enabled(if: SecureEnclave.isAvailable)) func anOfferMaySayNothingButNothingFalse() throws {
        let key = try RoomPersonKey()
        let signature = try key.signConnection(roomID: "room-1", sdpSig: "sig-1")
        func isTrue(_ said: [String: Any]) -> Bool { RoomPersonProof.isTrue(in: said.merging(["sdp_sig": "sig-1"]) { a, _ in a }, roomID: "room-1") }
        #expect(isTrue([:]) && isTrue(["person_key": NSNull(), "person_sig": NSNull()]))
        #expect(isTrue(["person_key": key.publicKey, "person_sig": signature]))
        #expect(!isTrue(["person_key": pageKey, "person_sig": signature]))
        #expect(!isTrue(["person_key": key.publicKey]))
        #expect(!isTrue(["person_key": key.publicKey, "person_sig": signature, "sdp_sig": "sig-2"]))

        // From the host, when the link says who that is.
        let whole: [String: Any] = ["person_key": key.publicKey, "person_sig": signature, "sdp_sig": "sig-1"]
        #expect(RoomPersonProof.isTrue(in: whole, roomID: "room-1", mustBe: RoomPersonProof.fingerprint(of: key.publicKey)))
        #expect(!RoomPersonProof.isTrue(in: whole, roomID: "room-1", mustBe: pageFingerprint))
        #expect(!RoomPersonProof.isTrue(in: ["sdp_sig": "sig-1"], roomID: "room-1", mustBe: pageFingerprint))
    }

    @Test func aLinkKeepsWhoItsHostIs() throws {
        let link = try RoomFragmentLink.parse("https://relay.example/r/room-1#t=tok&k=\(RoomFragmentLink.base64URLEncode(Data(count: 32)))&f=\(pageFingerprint)")
        #expect(link.hostFingerprint == pageFingerprint)
        for url in [link.buildURL(), link.buildDeepLink(urlScheme: "xdive")] {
            #expect(try RoomFragmentLink.parse(url).hostFingerprint == pageFingerprint)
        }
    }

    @Test func badInputIsANo() {
        for bad in ["", "!!", "AAAA", String(pageKey.prefix(80)), pageSignature + "AA"] {
            #expect(!RoomPersonProof.signed(by: bad, "words", about, signature: pageSignature))
            #expect(!RoomPersonProof.signed(by: pageKey, "words", about, signature: bad))
            #expect(RoomPersonProof.fingerprint(of: bad) == nil)
        }
    }
}
