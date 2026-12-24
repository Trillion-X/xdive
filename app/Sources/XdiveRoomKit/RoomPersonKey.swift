import CryptoKit
import Foundation

/// The key this Mac or phone proves who it is with, and the check of someone else's. Byte for byte what
/// `do-work/person_key.mjs` in tools/share-live-screens-and-surfaces writes and reads; its header says why.
public struct RoomPersonKey: Sendable {
    private let key: SecureEnclave.P256.Signing.PrivateKey

    /// Made inside this device's security chip, which signs with it and never gives it out.
    public init() throws {
        // Signing still works while the screen is locked, so a room stays open.
        guard let access = SecAccessControlCreateWithFlags(
            nil, kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly, .privateKeyUsage, nil
        ) else { throw CocoaError(.featureUnsupported) }
        key = try .init(accessControl: access)
    }

    /// The same key again, from what `saved` gave. Another device cannot use it.
    public init(saved: Data) throws { key = try .init(dataRepresentation: saved) }

    /// Not the key itself: a form only this device's chip can open.
    public var saved: Data { key.dataRepresentation }

    public var publicKey: String { RoomFragmentLink.base64URLEncode(key.publicKey.x963Representation) }

    public func sign(_ purpose: String, _ about: [String]) throws -> String {
        let signature = try key.signature(for: RoomPersonProof.signedText(purpose, about))
        return RoomFragmentLink.base64URLEncode(signature.rawRepresentation)
    }

    /// Signs an offer or answer by signing its `sdp_sig`, which already covers all of its details.
    public func signConnection(roomID: String, sdpSig: String) throws -> String {
        try sign("connection", [roomID, sdpSig])
    }
}

public enum RoomPersonProof {
    /// What a link carries to say who its host is.
    public static func fingerprint(of publicKey: String) -> String? {
        guard let point = point(publicKey) else { return nil }
        return RoomFragmentLink.base64URLEncode(Data(SHA256.hash(data: point)))
    }

    /// True only when the holder of `publicKey` signed exactly this, for this purpose. Bad input is a no.
    public static func signed(by publicKey: String, _ purpose: String, _ about: [String], signature: String) -> Bool {
        guard let point = point(publicKey),
              let key = try? P256.Signing.PublicKey(x963Representation: point),
              let bytes = RoomFragmentLink.base64URLDecode(signature),
              let signature = try? P256.Signing.ECDSASignature(rawRepresentation: bytes) else { return false }
        return key.isValidSignature(signature, for: signedText(purpose, about))
    }

    /// Check `sdp_sig` first: this says who signed, not what the connection's details are.
    public static func connectionSigned(by publicKey: String, roomID: String, sdpSig: String, signature: String) -> Bool {
        signed(by: publicKey, "connection", [roomID, sdpSig], signature: signature)
    }

    static func signedText(_ purpose: String, _ about: [String]) -> Data {
        (["xdive-person-v1", purpose] + about).reduce(into: Data()) { out, part in
            let text = Data(part.utf8)
            withUnsafeBytes(of: UInt32(text.count).bigEndian) { out.append(contentsOf: $0) }
            out.append(text)
        }
    }

    private static func point(_ publicKey: String) -> Data? {
        guard let point = RoomFragmentLink.base64URLDecode(publicKey), point.count == 65, point.first == 4 else { return nil }
        return point
    }
}
