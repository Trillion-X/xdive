import Foundation
import Security
#if canImport(WatchConnectivity) && !os(macOS)
import WatchConnectivity
#endif

/// Stored room bearer record isolated inside `ai.xdive.watch.room-tokens` Keychain service.
/// Completely decoupled from any external account OAuth token.
public struct WatchRoomTokenRecord: Codable, Sendable, Equatable, Identifiable {
    public var roomID: String
    public var watchRoomToken: String
    public var originURL: String
    public var e2eeKeyBase64URL: String?
    public var scopes: [String]
    public var expiresAtMs: Int64
    public var label: String?

    public var id: String { roomID }

    public init(
        roomID: String,
        watchRoomToken: String,
        originURL: String,
        e2eeKeyBase64URL: String? = nil,
        scopes: [String] = ["room:read", "room:steer", "room:approve:low", "audio:attention", "haptic:recv"],
        expiresAtMs: Int64,
        label: String? = nil
    ) {
        self.roomID = roomID
        self.watchRoomToken = watchRoomToken
        self.originURL = originURL
        self.e2eeKeyBase64URL = e2eeKeyBase64URL
        self.scopes = scopes
        self.expiresAtMs = expiresAtMs
        self.label = label
    }

    public var isExpired: Bool {
        Int64(Date().timeIntervalSince1970 * 1000) >= expiresAtMs
    }

    public var userInfoDictionary: [String: Any] {
        var dict: [String: Any] = [
            "xdive_watch_room_v1": true,
            "room_id": roomID,
            "watch_room_token": watchRoomToken,
            "origin_url": originURL,
            "scopes": scopes,
            "expires_at_ms": expiresAtMs,
        ]
        if let e2eeKeyBase64URL { dict["e2ee_key_b64"] = e2eeKeyBase64URL }
        if let label { dict["label"] = label }
        return dict
    }

    public static func from(userInfo: [String: Any]) -> WatchRoomTokenRecord? {
        guard (userInfo["xdive_watch_room_v1"] as? Bool) == true,
              let roomID = userInfo["room_id"] as? String,
              let token = userInfo["watch_room_token"] as? String,
              let origin = userInfo["origin_url"] as? String else {
            return nil
        }
        let scopes = (userInfo["scopes"] as? [String]) ?? ["room:read", "room:steer", "room:approve:low"]
        let expiresAtMs: Int64
        if let num = userInfo["expires_at_ms"] as? NSNumber {
            expiresAtMs = num.int64Value
        } else {
            expiresAtMs = Int64(Date().addingTimeInterval(86_400).timeIntervalSince1970 * 1000)
        }
        return WatchRoomTokenRecord(
            roomID: roomID,
            watchRoomToken: token,
            originURL: origin,
            e2eeKeyBase64URL: userInfo["e2ee_key_b64"] as? String,
            scopes: scopes,
            expiresAtMs: expiresAtMs,
            label: userInfo["label"] as? String
        )
    }
}

/// Keychain-backed room token vault (`ai.xdive.watch.room-tokens`).
/// Supports standalone 6-char code redemption (`POST /api/devices/watch-pair`)
/// and companion `WCSession.transferUserInfo` handoff without any external account login.
public final class WatchRoomTokenVault: @unchecked Sendable {
    public static let defaultService = "ai.xdive.watch.room-tokens"
    public let service: String
    private let accessGroup: String?
    private let lock = NSLock()

    public init(service: String = WatchRoomTokenVault.defaultService, accessGroup: String? = nil) {
        self.service = service
        self.accessGroup = accessGroup
    }

    @discardableResult
    public func save(_ record: WatchRoomTokenRecord) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard let encoded = try? JSONEncoder().encode(record) else { return false }
        var query = baseQuery(account: record.roomID)
        SecItemDelete(query as CFDictionary)
        query[kSecValueData as String] = encoded
        #if os(iOS) || os(watchOS)
        query[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        #endif
        return SecItemAdd(query as CFDictionary, nil) == errSecSuccess
    }

    public func load(roomID: String) -> WatchRoomTokenRecord? {
        lock.lock()
        defer { lock.unlock() }
        var query = baseQuery(account: roomID)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var out: AnyObject?
        guard SecItemCopyMatching(query as CFDictionary, &out) == errSecSuccess,
              let data = out as? Data else {
            return nil
        }
        return try? JSONDecoder().decode(WatchRoomTokenRecord.self, from: data)
    }

    public func listAll() -> [WatchRoomTokenRecord] {
        lock.lock()
        defer { lock.unlock() }
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitAll,
        ]
        if let accessGroup {
            query[kSecAttrAccessGroup as String] = accessGroup
        }
        var out: AnyObject?
        guard SecItemCopyMatching(query as CFDictionary, &out) == errSecSuccess,
              let items = out as? [Data] else {
            return []
        }
        return items.compactMap { try? JSONDecoder().decode(WatchRoomTokenRecord.self, from: $0) }
    }

    @discardableResult
    public func remove(roomID: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return SecItemDelete(baseQuery(account: roomID) as CFDictionary) == errSecSuccess
    }

    public func removeAll() {
        lock.lock()
        defer { lock.unlock() }
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
        ]
        if let accessGroup {
            query[kSecAttrAccessGroup as String] = accessGroup
        }
        SecItemDelete(query as CFDictionary)
    }

    /// Redeems a 6-character pairing code directly against `POST /api/devices/watch-pair`.
    public func redeemPairCode(
        _ code: String,
        origin: URL,
        deviceID: String = "watch_\(UUID().uuidString.prefix(8))",
        session: URLSession = .shared
    ) async throws -> WatchRoomTokenRecord {
        let url = origin
            .appendingPathComponent("api")
            .appendingPathComponent("devices")
            .appendingPathComponent("watch-pair")
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let body: [String: String] = [
            "action": "redeem",
            "code": code.trimmingCharacters(in: .whitespacesAndNewlines).uppercased(),
            "device_id": deviceID,
        ]
        req.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (data, response) = try await session.data(for: req)
        guard let http = response as? HTTPURLResponse else {
            throw RoomTransportError.invalidEndpoint
        }
        if http.statusCode == 410 {
            throw RoomTransportError.roomRevoked
        }
        guard (200..<300).contains(http.statusCode) else {
            throw RoomTransportError.httpStatus(http.statusCode, String(data: data, encoding: .utf8) ?? "")
        }
        let result = try JSONDecoder().decode(WatchPairRedeemResult.self, from: data)
        let record = WatchRoomTokenRecord(
            roomID: result.roomID,
            watchRoomToken: result.watchRoomToken,
            originURL: result.originURL,
            e2eeKeyBase64URL: result.e2eeKeyBase64URL,
            scopes: result.scopes,
            expiresAtMs: result.expiresAtMs
        )
        _ = save(record)
        return record
    }

    /// Transfers a scoped room token to a paired Watch via `WCSession.transferUserInfo`.
    @discardableResult
    public func sendToPairedWatch(_ record: WatchRoomTokenRecord) -> Bool {
        #if os(iOS) && canImport(WatchConnectivity)
        guard WCSession.isSupported() else { return false }
        let wc = WCSession.default
        guard wc.activationState == .activated, wc.isPaired else { return false }
        wc.transferUserInfo(record.userInfoDictionary)
        return true
        #else
        return false
        #endif
    }

    private func baseQuery(account: String) -> [String: Any] {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        if let accessGroup {
            query[kSecAttrAccessGroup as String] = accessGroup
        }
        return query
    }
}
