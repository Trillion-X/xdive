import CryptoKit
import Foundation

/// The room's sealed data envelope (`k_data`), byte for byte what `do-work/e2ee_crypto.mjs` writes and reads:
/// key = HKDF-SHA256(room key, salt: room id, info: "xdive-data-aead-v1", 32 bytes);
/// IV = 4 random bytes + the 8-byte big-endian seq; AAD = "room|surface|actor|seq";
/// ciphertext = AES-GCM ciphertext followed by its 16-byte tag.
/// The room key is only passed in. Nothing here stores, logs or prints it.
public enum RoomDataSeal {
    public static let info = Data("xdive-data-aead-v1".utf8)

    public struct Envelope: Codable, Equatable, Sendable {
        public var v: Int
        public var alg: String
        public var room_id: String
        public var surface_id: String
        public var actor_id: String
        public var seq: Int
        public var content_type: String
        public var iv_b64: String
        public var ct_b64: String
    }

    public enum Failure: Error, Equatable, Sendable {
        case invalidKey
        case malformed
        case openFailed
    }

    public static func seal(
        _ plaintext: Data,
        keyData: Data,
        roomID: String,
        surfaceID: String,
        actorID: String,
        seq: Int,
        contentType: String = "application/json"
    ) throws -> Envelope {
        let room = roomID.trimmingCharacters(in: .whitespacesAndNewlines)
        let surface = surfaceID.isEmpty ? "*" : surfaceID
        let key = try dataKey(keyData, roomID: room)
        var iv = Data(count: 12)
        var generator = SystemRandomNumberGenerator()
        for index in 0..<4 {
            iv[index] = UInt8.random(in: 0...255, using: &generator)
        }
        withUnsafeBytes(of: UInt64(seq).bigEndian) { iv.replaceSubrange(4..<12, with: $0) }
        let box = try AES.GCM.seal(
            plaintext,
            using: key,
            nonce: AES.GCM.Nonce(data: iv),
            authenticating: aad(room: room, surface: surface, actor: actorID, seq: seq)
        )
        return Envelope(
            v: 1,
            alg: "A256GCM",
            room_id: room,
            surface_id: surface,
            actor_id: actorID,
            seq: seq,
            content_type: contentType,
            iv_b64: base64URL(iv),
            ct_b64: base64URL(box.ciphertext + box.tag)
        )
    }

    public static func open(_ envelope: Envelope, keyData: Data, roomID: String) throws -> Data {
        let room = roomID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard envelope.v == 1, envelope.alg == "A256GCM", envelope.room_id == room else { throw Failure.malformed }
        let key = try dataKey(keyData, roomID: room)
        guard let iv = decodeBase64URL(envelope.iv_b64), iv.count == 12,
              let sealed = decodeBase64URL(envelope.ct_b64), sealed.count >= 16 else {
            throw Failure.malformed
        }
        do {
            let box = try AES.GCM.SealedBox(
                nonce: AES.GCM.Nonce(data: iv),
                ciphertext: Data(sealed.dropLast(16)),
                tag: Data(sealed.suffix(16))
            )
            return try AES.GCM.open(
                box,
                using: key,
                authenticating: aad(room: room, surface: envelope.surface_id, actor: envelope.actor_id, seq: envelope.seq)
            )
        } catch {
            throw Failure.openFailed
        }
    }

    private static func dataKey(_ keyData: Data, roomID: String) throws -> SymmetricKey {
        guard keyData.count == 32, !roomID.isEmpty else { throw Failure.invalidKey }
        return HKDF<SHA256>.deriveKey(
            inputKeyMaterial: SymmetricKey(data: keyData),
            salt: Data(roomID.utf8),
            info: info,
            outputByteCount: 32
        )
    }

    private static func aad(room: String, surface: String, actor: String, seq: Int) -> Data {
        Data("\(room)|\(surface)|\(actor)|\(seq)".utf8)
    }

    private static func base64URL(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    private static func decodeBase64URL(_ raw: String) -> Data? {
        var text = raw.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        let remainder = text.count % 4
        if remainder > 0 {
            text.append(String(repeating: "=", count: 4 - remainder))
        }
        return Data(base64Encoded: text)
    }
}
