import CryptoKit
import Foundation

/// Errors emitted by strict fragment-only E2EE link parsing and envelope crypto.
public enum RoomFragmentError: Error, Equatable, LocalizedError, Sendable {
    case invalidURL
    case querySecretForbidden(String)
    case missingFragment
    case missingRoomID
    case missingToken
    case missingKey
    case invalidBase64Key
    case invalidOrigin
    case invalidCiphertext
    case unsupportedVersion

    public var errorDescription: String? {
        switch self {
        case .invalidURL:
            return "The room link is not a valid URL."
        case let .querySecretForbidden(name):
            return "Refused room link because secret parameter '\(name)' was placed in the query string instead of the URL fragment."
        case .missingFragment:
            return "The room link is missing its encrypted #fragment section."
        case .missingRoomID:
            return "The room link is missing a room identifier."
        case .missingToken:
            return "The room link fragment is missing 't' (room token)."
        case .missingKey:
            return "The room link fragment is missing 'k' (encryption key)."
        case .invalidBase64Key:
            return "The room link encryption key is not valid base64url bytes."
        case .invalidOrigin:
            return "The room link origin is invalid."
        case .invalidCiphertext:
            return "Encrypted room payload failed authentication."
        case .unsupportedVersion:
            return "Unsupported room envelope version."
        }
    }
}

/// Zero-knowledge room link keeping secrets exclusively in the URL fragment:
/// `https://join.goxdive.com/r/<room_id>#t=<token>&k=<e2ee_key>&f=<host_fingerprint>&e=<origin>`
/// Any `?token=`, `?t=`, `?k=`, or `?key=` query parameter is hard-rejected fail-closed.
public struct RoomFragmentLink: Sendable, Equatable {
    private static let forbiddenQueryNames: Set<String> = [
        "t", "tok", "token", "k", "key", "e2ee_key", "secret", "room_token",
    ]

    public let roomID: String
    public let token: String
    public let keyData: Data
    /// Whose link this is: the host in the room must prove to hold this key. Older links do not say.
    public let hostFingerprint: String?
    public let origin: URL
    public let scheme: String
    /// The web address this link was read from, exactly as it was given. nil for a link of the app's own scheme.
    public private(set) var given: URL?

    /// What the room page is loaded with: the link as it was given, and the same link as a web address when an app opened it.
    public var pageURL: URL { given ?? buildURL() }

    /// The same room link carrying a different pass (for example a shared-link visitor's own pass).
    public func withToken(_ newToken: String) -> RoomFragmentLink {
        (try? RoomFragmentLink(
            roomID: roomID,
            token: newToken,
            keyData: keyData,
            hostFingerprint: hostFingerprint,
            origin: origin,
            scheme: scheme
        )) ?? self
    }

    public init(
        roomID: String,
        token: String,
        keyData: Data,
        hostFingerprint: String? = nil,
        origin: URL,
        scheme: String = "https"
    ) throws {
        let trimmedRoom = roomID.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedToken = token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedRoom.isEmpty else { throw RoomFragmentError.missingRoomID }
        guard !trimmedToken.isEmpty else { throw RoomFragmentError.missingToken }
        guard keyData.count >= 16 else { throw RoomFragmentError.invalidBase64Key }
        self.roomID = trimmedRoom
        self.token = trimmedToken
        self.keyData = keyData
        self.hostFingerprint = hostFingerprint
        self.origin = origin
        self.scheme = scheme
    }

    public var keyBase64URL: String {
        Self.base64URLEncode(keyData)
    }

    /// Parses a room link strictly, rejecting any secret placed in URL query items.
    public static func parse(_ raw: String, defaultOrigin: URL = URL(string: "https://join.goxdive.com")!) throws -> RoomFragmentLink {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let components = URLComponents(string: trimmed) else {
            throw RoomFragmentError.invalidURL
        }
        return try parse(components: components, defaultOrigin: defaultOrigin)
    }

    public static func parse(_ url: URL, defaultOrigin: URL = URL(string: "https://join.goxdive.com")!) throws -> RoomFragmentLink {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            throw RoomFragmentError.invalidURL
        }
        return try parse(components: components, defaultOrigin: defaultOrigin)
    }

    private static func parse(components: URLComponents, defaultOrigin: URL) throws -> RoomFragmentLink {
        // Hard-reject secret query parameters before reading anything else.
        if let queryItems = components.queryItems {
            for item in queryItems {
                let lowered = item.name.lowercased()
                if forbiddenQueryNames.contains(lowered) {
                    throw RoomFragmentError.querySecretForbidden(item.name)
                }
            }
        }
        if let rawQuery = components.percentEncodedQuery?.lowercased(), !rawQuery.isEmpty {
            let pairs = rawQuery.split(separator: "&")
            for pair in pairs {
                let name = String(pair.split(separator: "=", maxSplits: 1).first ?? "")
                if forbiddenQueryNames.contains(name) {
                    throw RoomFragmentError.querySecretForbidden(name)
                }
            }
        }

        guard let fragment = components.percentEncodedFragment, !fragment.isEmpty else {
            throw RoomFragmentError.missingFragment
        }

        let fragMap = parseKeyValueList(fragment)
        guard let token = fragMap["t"], !token.isEmpty else {
            throw RoomFragmentError.missingToken
        }
        guard let keyRaw = fragMap["k"], !keyRaw.isEmpty else {
            throw RoomFragmentError.missingKey
        }
        guard let keyData = base64URLDecode(keyRaw), keyData.count >= 16 else {
            throw RoomFragmentError.invalidBase64Key
        }

        let roomID = extractRoomID(from: components, fragmentMap: fragMap)
        guard !roomID.isEmpty else {
            throw RoomFragmentError.missingRoomID
        }

        let resolvedOrigin: URL
        if let explicitOrigin = fragMap["e"], !explicitOrigin.isEmpty {
            guard let parsed = URL(string: explicitOrigin),
                  let scheme = parsed.scheme?.lowercased(),
                  scheme == "https" || scheme == "http",
                  parsed.host != nil else {
                throw RoomFragmentError.invalidOrigin
            }
            resolvedOrigin = parsed
        } else if let host = components.host,
                  let urlScheme = components.scheme?.lowercased(),
                  urlScheme == "https" || urlScheme == "http" {
            var originComp = URLComponents()
            originComp.scheme = urlScheme
            originComp.host = host
            originComp.port = components.port
            resolvedOrigin = originComp.url ?? defaultOrigin
        } else {
            resolvedOrigin = defaultOrigin
        }

        var link = try RoomFragmentLink(
            roomID: roomID,
            token: token,
            keyData: keyData,
            hostFingerprint: fragMap["f"].flatMap { $0.isEmpty ? nil : $0 },
            origin: resolvedOrigin,
            scheme: components.scheme?.lowercased() ?? "https"
        )
        if link.scheme == "https" || link.scheme == "http" { link.given = components.url }
        return link
    }

    /// Builds a canonical fragment-only HTTPS room link (`https://.../r/<id>#t=...&k=...&e=...`).
    public func buildURL(includeExplicitOrigin: Bool = true) -> URL {
        var components = URLComponents(url: origin, resolvingAgainstBaseURL: false) ?? URLComponents()
        components.path = "/r/\(Self.percentEncodeComponent(roomID))"
        components.query = nil
        var parts = [
            "t=\(Self.percentEncodeComponent(token))",
            "k=\(keyBase64URL)",
        ] + hostPart
        if includeExplicitOrigin {
            parts.append("e=\(Self.percentEncodeComponent(origin.absoluteString))")
        }
        components.percentEncodedFragment = parts.joined(separator: "&")
        return components.url ?? origin
    }

    /// Builds a custom app-scheme deep link (`<scheme>://room/<id>#t=...&k=...&e=...`).
    public func buildDeepLink(urlScheme: String) -> URL {
        var components = URLComponents()
        components.scheme = urlScheme
        components.host = "room"
        components.path = "/\(Self.percentEncodeComponent(roomID))"
        components.query = nil
        components.percentEncodedFragment = ([
            "t=\(Self.percentEncodeComponent(token))",
            "k=\(keyBase64URL)",
            "e=\(Self.percentEncodeComponent(origin.absoluteString))",
        ] + hostPart).joined(separator: "&")
        return components.url ?? origin
    }

    private var hostPart: [String] { hostFingerprint.map { ["f=\(Self.percentEncodeComponent($0))"] } ?? [] }

    private static func extractRoomID(from components: URLComponents, fragmentMap: [String: String]) -> String {
        if let fromFrag = fragmentMap["r"], !fromFrag.isEmpty {
            return fromFrag
        }
        let segments = components.path
            .split(separator: "/")
            .map(String.init)
            .filter { !$0.isEmpty }
        if let idx = segments.firstIndex(of: "r"), idx + 1 < segments.count {
            return segments[idx + 1]
        }
        if let idx = segments.firstIndex(of: "room"), idx + 1 < segments.count {
            return segments[idx + 1]
        }
        if components.host?.lowercased() == "room", let first = segments.first {
            return first
        }
        return segments.last ?? ""
    }

    private static func parseKeyValueList(_ encoded: String) -> [String: String] {
        var result: [String: String] = [:]
        for pair in encoded.split(separator: "&") {
            let pieces = pair.split(separator: "=", maxSplits: 1)
            guard pieces.count == 2 else { continue }
            let key = String(pieces[0]).removingPercentEncoding ?? String(pieces[0])
            let value = String(pieces[1]).removingPercentEncoding ?? String(pieces[1])
            result[key] = value
        }
        return result
    }

    public static func base64URLEncode(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    public static func base64URLDecode(_ value: String) -> Data? {
        var base64 = value
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        let remainder = base64.count % 4
        if remainder != 0 {
            base64 += String(repeating: "=", count: 4 - remainder)
        }
        return Data(base64Encoded: base64)
    }

    private static func percentEncodeComponent(_ value: String) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        return value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
    }
}

/// Encrypted envelope sealed with HKDF-SHA256 derived AES-256-GCM key.
public struct RoomSealedEnvelope: Codable, Sendable, Equatable {
    public var v: Int
    public var salt: String
    public var ct: String

    public init(v: Int = 1, salt: String, ct: String) {
        self.v = v
        self.salt = salt
        self.ct = ct
    }
}

/// Room payload E2EE crypto using `CryptoKit` HKDF-SHA256 + `AES.GCM`.
public enum RoomEnvelopeCrypto {
    public static let defaultInfo = Data("xdive.room.envelope.v1".utf8)

    public static func generateRoomKey(byteCount: Int = 32) -> Data {
        let key = SymmetricKey(size: SymmetricKeySize(bitCount: max(128, byteCount * 8)))
        return key.withUnsafeBytes { Data($0) }
    }

    public static func deriveKey(
        masterKeyData: Data,
        salt: Data,
        info: Data = defaultInfo
    ) -> SymmetricKey {
        let inputKey = SymmetricKey(data: masterKeyData)
        return HKDF<SHA256>.deriveKey(
            inputKeyMaterial: inputKey,
            salt: salt,
            info: info,
            outputByteCount: 32
        )
    }

    public static func seal(
        _ plaintext: Data,
        masterKeyData: Data,
        roomID: String,
        salt: Data? = nil
    ) throws -> RoomSealedEnvelope {
        let chosenSalt = salt ?? generateRoomKey(byteCount: 16)
        let derived = deriveKey(masterKeyData: masterKeyData, salt: chosenSalt)
        let aad = Data(roomID.utf8)
        let sealed = try AES.GCM.seal(plaintext, using: derived, authenticating: aad)
        guard let combined = sealed.combined else {
            throw RoomFragmentError.invalidCiphertext
        }
        return RoomSealedEnvelope(
            v: 1,
            salt: RoomFragmentLink.base64URLEncode(chosenSalt),
            ct: RoomFragmentLink.base64URLEncode(combined)
        )
    }

    public static func open(
        _ envelope: RoomSealedEnvelope,
        masterKeyData: Data,
        roomID: String
    ) throws -> Data {
        guard envelope.v == 1 else {
            throw RoomFragmentError.unsupportedVersion
        }
        guard let salt = RoomFragmentLink.base64URLDecode(envelope.salt),
              let combined = RoomFragmentLink.base64URLDecode(envelope.ct) else {
            throw RoomFragmentError.invalidCiphertext
        }
        let derived = deriveKey(masterKeyData: masterKeyData, salt: salt)
        let box = try AES.GCM.SealedBox(combined: combined)
        let aad = Data(roomID.utf8)
        do {
            return try AES.GCM.open(box, using: derived, authenticating: aad)
        } catch {
            throw RoomFragmentError.invalidCiphertext
        }
    }
}
