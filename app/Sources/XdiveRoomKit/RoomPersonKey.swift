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

    /// This device's one key: the one in `file`, or a new one that is saved there. xDive's service reads `fingerprint`
    /// from the same file, for the links it makes.
    public static func kept(in file: URL) throws -> RoomPersonKey {
        struct Kept: Codable { let saved: Data; let fingerprint: String }
        if let kept = try? JSONDecoder().decode(Kept.self, from: Data(contentsOf: file)),
           let key = try? RoomPersonKey(saved: kept.saved) { return key }
        let key = try RoomPersonKey()
        guard let fingerprint = RoomPersonProof.fingerprint(of: key.publicKey) else { throw CocoaError(.coderInvalidValue) }
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(Kept(saved: key.saved, fingerprint: fingerprint)).write(to: file, options: .atomic)
        return key
    }

    /// This device's key for one host, in a file of its own: a different one for each, so two hosts cannot find out that they
    /// know the same person. nil when that is not a host's fingerprint; it comes from a link, so it is never a path as it is.
    public static func kept(for host: String, in folder: URL) throws -> RoomPersonKey? {
        guard let print = RoomFragmentLink.base64URLDecode(host), print.count == 32 else { return nil }
        return try kept(in: folder.appendingPathComponent("\(RoomFragmentLink.base64URLEncode(print)).json"))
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

    /// Whether what an offer or answer says about who signed it is true (`checkConnectionProof` in person_key.mjs). Older
    /// apps and pages say nothing, and that is fine, except from the host when the link says who that is: `mustBe`.
    public static func isTrue(in message: [String: Any], roomID: String, mustBe fingerprint: String? = nil) -> Bool {
        let (key, signature) = (message["person_key"] as? String, message["person_sig"] as? String)
        if key == nil, signature == nil { return fingerprint == nil }
        if let fingerprint, key.flatMap(Self.fingerprint(of:)) != fingerprint { return false }
        guard let key, let signature, let sdpSig = message["sdp_sig"] as? String else { return false }
        return connectionSigned(by: key, roomID: roomID, sdpSig: sdpSig, signature: signature)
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
