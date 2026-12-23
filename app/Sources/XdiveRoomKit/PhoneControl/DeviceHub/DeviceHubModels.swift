import CryptoKit
import Foundation
import Security

/// Durable controller identity presented to iOS RemotePairing during Pair Setup and Pair Verify.
public struct DeviceHubControllerIdentity:
    Codable,
    CustomDebugStringConvertible,
    CustomStringConvertible,
    Equatable,
    Sendable
{
    public let identifier: UUID
    /// 40-character hexadecimal controller UDID.
    public let udid: String
    /// Exactly 32 bytes of Ed25519 private signing key material.
    public let longTermSecretKey: Data
    /// Exactly 16 bytes of non-zero random alternate IRK material.
    public let alternateIRK: Data

    public init(
        identifier: UUID,
        udid: String,
        longTermSecretKey: Data,
        alternateIRK: Data
    ) {
        self.identifier = identifier
        self.udid = udid
        self.longTermSecretKey = longTermSecretKey
        self.alternateIRK = alternateIRK
    }

    /// Generates a fresh cryptographic controller identity.
    public static func generate() -> DeviceHubControllerIdentity {
        let key = Curve25519.Signing.PrivateKey()
        let udidBytes = randomNonZeroBytes(count: 20)
        let udid = udidBytes.map { String(format: "%02x", $0) }.joined()
        let irk = randomNonZeroBytes(count: 16)
        return DeviceHubControllerIdentity(
            identifier: UUID(),
            udid: udid,
            longTermSecretKey: key.rawRepresentation,
            alternateIRK: irk
        )
    }

    public var isValid: Bool {
        udid.count == 40
            && longTermSecretKey.count == 32
            && longTermSecretKey.contains(where: { $0 != 0 })
            && alternateIRK.count == 16
            && alternateIRK.contains(where: { $0 != 0 })
    }

    public var description: String {
        "<redacted-devicehub-controller-identity>"
    }

    public var debugDescription: String {
        description
    }

    private static func randomNonZeroBytes(count: Int) -> Data {
        var bytes = Data(count: count)
        for _ in 0 ..< 8 {
            let status = bytes.withUnsafeMutableBytes { buffer -> OSStatus in
                guard let base = buffer.baseAddress else { return errSecParam }
                return SecRandomCopyBytes(kSecRandomDefault, count, base)
            }
            if status == errSecSuccess, bytes.contains(where: { $0 != 0 }) {
                return bytes
            }
        }
        // Cryptographic fallback using SystemRandomNumberGenerator if SecRandomCopyBytes fails.
        var rng = SystemRandomNumberGenerator()
        var fallback = Data((0 ..< count).map { _ in UInt8.random(in: 0 ... 255, using: &rng) })
        if !fallback.contains(where: { $0 != 0 }), !fallback.isEmpty {
            fallback[0] = 1
        }
        return fallback
    }
}

/// Durable completion state of a RemotePairing peer record.
public enum DeviceHubPairingCompletion: String, Codable, Equatable, Sendable {
    case provisional
    case committed
}

/// Authenticated peer record saved to Keychain after Pair Setup M5/M6.
public struct DeviceHubTargetRecord:
    Codable,
    CustomDebugStringConvertible,
    CustomStringConvertible,
    Equatable,
    Sendable
{
    public let deviceID: String
    public let accountIdentifier: String
    public let peerIdentifier: String
    /// Exactly 32 bytes of target Ed25519 public key material.
    public let peerPublicKey: Data
    /// Exactly 16 bytes of target alternate IRK material.
    public let peerAlternateIRK: Data
    public let displayName: String
    public let productType: String
    public var completion: DeviceHubPairingCompletion

    public init(
        deviceID: String,
        accountIdentifier: String,
        peerIdentifier: String,
        peerPublicKey: Data,
        peerAlternateIRK: Data,
        displayName: String,
        productType: String,
        completion: DeviceHubPairingCompletion
    ) {
        self.deviceID = deviceID
        self.accountIdentifier = accountIdentifier
        self.peerIdentifier = peerIdentifier
        self.peerPublicKey = peerPublicKey
        self.peerAlternateIRK = peerAlternateIRK
        self.displayName = displayName
        self.productType = productType
        self.completion = completion
    }

    public var isValid: Bool {
        !deviceID.isEmpty
            && !peerIdentifier.isEmpty
            && peerPublicKey.count == 32
            && peerAlternateIRK.count == 16
            && peerAlternateIRK.contains(where: { $0 != 0 })
    }

    public var description: String {
        "<redacted-devicehub-target-record name=\(displayName) completion=\(completion.rawValue)>"
    }

    public var debugDescription: String {
        description
    }
}

/// Resolves spoken or friendly iOS app names to canonical bundle identifiers.
public enum DeviceHubKnownApps {
    private static let table: [String: String] = [
        "safari": "com.apple.mobilesafari",
        "settings": "com.apple.Preferences",
        "messages": "com.apple.MobileSMS",
        "imessage": "com.apple.MobileSMS",
        "maps": "com.apple.Maps",
        "apple maps": "com.apple.Maps",
        "phone": "com.apple.mobilephone",
        "camera": "com.apple.camera",
        "photos": "com.apple.mobileslideshow",
        "notes": "com.apple.mobilenotes",
        "clock": "com.apple.mobiletimer",
        "calculator": "com.apple.calculator",
        "calendar": "com.apple.mobilecal",
        "mail": "com.apple.mobilemail",
        "weather": "com.apple.weather",
        "app store": "com.apple.AppStore",
        "appstore": "com.apple.AppStore",
        "music": "com.apple.Music",
        "apple music": "com.apple.Music",
        "spotify": "com.spotify.client",
        "uber": "com.ubercab.UberClient",
        "youtube": "com.google.ios.youtube",
        "instagram": "com.burbn.instagram",
        "whatsapp": "net.whatsapp.WhatsApp",
        "slack": "com.tinyspeck.chatlyio",
        "trillion": "ai.gettrillion.ios",
        "contacts": "com.apple.MobileAddressBook",
        "reminders": "com.apple.reminders",
        "files": "com.apple.DocumentsApp",
        "facetime": "com.apple.facetime",
        "health": "com.apple.Health",
        "wallet": "com.apple.Passbook",
        "shortcuts": "com.apple.shortcuts",
        "voice memos": "com.apple.VoiceMemos",
        "podcasts": "com.apple.podcasts",
        "books": "com.apple.iBooks",
        "news": "com.apple.news",
        "stocks": "com.apple.stocks",
        "compass": "com.apple.compass",
        "translate": "com.apple.Translate",
        "home": "com.apple.Home",
        "journal": "com.apple.journal",
        "passwords": "com.apple.Passwords",
    ]

    /// Maps a friendly app name (e.g. `"Safari"`) to its iOS bundle ID, or passes dotted bundle IDs through verbatim.
    public static func resolve(_ appNameOrBundleID: String) -> String {
        let trimmed = appNameOrBundleID
            .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "\"'")))
        guard !trimmed.isEmpty else { return "" }

        if isDottedBundleIdentifier(trimmed) {
            return trimmed
        }

        let lowered = normalizedName(trimmed)
        if let match = table[lowered] {
            return match
        }

        if lowered.hasSuffix(" app") {
            let withoutApp = String(lowered.dropLast(4)).trimmingCharacters(in: .whitespaces)
            if let match = table[withoutApp] {
                return match
            }
        }

        return trimmed
    }

    private static func normalizedName(_ raw: String) -> String {
        raw.lowercased()
            .split(whereSeparator: { $0.isWhitespace })
            .joined(separator: " ")
    }

    private static func isDottedBundleIdentifier(_ value: String) -> Bool {
        guard !value.contains(where: { $0.isWhitespace }) else { return false }
        let parts = value.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count >= 2, parts.allSatisfy({ !$0.isEmpty }) else { return false }
        return true
    }
}

/// Pure US-ASCII to USB HID Keyboard/Keypad usage + modifier translation table.
public enum DeviceHubHIDKeyboard {
    public static let shiftModifier: UInt8 = 0x02
    public static let returnUsage: UInt16 = 0x28
    public static let escapeUsage: UInt16 = 0x29
    public static let backspaceUsage: UInt16 = 0x2A
    public static let tabUsage: UInt16 = 0x2B
    public static let spaceUsage: UInt16 = 0x2C

    public struct Keystroke: Equatable, Sendable {
        public let usage: UInt16
        public let modifiers: UInt8

        public init(usage: UInt16, modifiers: UInt8 = 0) {
            self.usage = usage
            self.modifiers = modifiers
        }
    }

    /// Translates one ASCII character (printable, newline, tab, or backspace) into a USB HID keystroke.
    public static func keystroke(for character: Character) -> Keystroke? {
        if character == "\n" || character == "\r" {
            return Keystroke(usage: returnUsage, modifiers: 0)
        }
        if character == "\t" {
            return Keystroke(usage: tabUsage, modifiers: 0)
        }
        if character == "\u{08}" || character == "\u{7F}" {
            return Keystroke(usage: backspaceUsage, modifiers: 0)
        }
        guard let ascii = character.asciiValue else {
            return nil
        }
        switch ascii {
        case 0x61 ... 0x7A:
            return Keystroke(usage: UInt16(ascii - 0x61) + 0x04, modifiers: 0)
        case 0x41 ... 0x5A:
            return Keystroke(usage: UInt16(ascii - 0x41) + 0x04, modifiers: shiftModifier)
        default:
            if let usage = unshiftedASCIIUsages[ascii] {
                return Keystroke(usage: usage, modifiers: 0)
            }
            if let usage = shiftedASCIIUsages[ascii] {
                return Keystroke(usage: usage, modifiers: shiftModifier)
            }
            return nil
        }
    }

    private static let unshiftedASCIIUsages: [UInt8: UInt16] = [
        0x20: 0x2C, // space
        0x27: 0x34, // '
        0x2C: 0x36, // ,
        0x2D: 0x2D, // -
        0x2E: 0x37, // .
        0x2F: 0x38, // /
        0x30: 0x27, // 0
        0x31: 0x1E, // 1
        0x32: 0x1F, // 2
        0x33: 0x20, // 3
        0x34: 0x21, // 4
        0x35: 0x22, // 5
        0x36: 0x23, // 6
        0x37: 0x24, // 7
        0x38: 0x25, // 8
        0x39: 0x26, // 9
        0x3B: 0x33, // ;
        0x3D: 0x2E, // =
        0x5B: 0x2F, // [
        0x5C: 0x31, // \
        0x5D: 0x30, // ]
        0x60: 0x35, // `
    ]

    private static let shiftedASCIIUsages: [UInt8: UInt16] = [
        0x21: 0x1E, // !
        0x22: 0x34, // "
        0x23: 0x20, // #
        0x24: 0x21, // $
        0x25: 0x22, // %
        0x26: 0x24, // &
        0x28: 0x26, // (
        0x29: 0x27, // )
        0x2A: 0x25, // *
        0x2B: 0x2E, // +
        0x3A: 0x33, // :
        0x3C: 0x36, // <
        0x3E: 0x37, // >
        0x3F: 0x38, // ?
        0x40: 0x1F, // @
        0x5E: 0x23, // ^
        0x5F: 0x2D, // _
        0x7B: 0x2F, // {
        0x7C: 0x31, // |
        0x7D: 0x30, // }
        0x7E: 0x35, // ~
    ]
}

// MARK: - Keychain Persistence Helpers on PhoneSecretStore

public extension PhoneSecretStore {
    static let deviceHubControllerIdentityKey = "devicehub_controller_identity_v1"
    static let deviceHubTargetRecordKey = "devicehub_target_record_v1"

    func loadDeviceHubControllerIdentity(
        for key: String = PhoneSecretStore.deviceHubControllerIdentityKey
    ) -> DeviceHubControllerIdentity? {
        guard let json = get(key), let data = json.data(using: .utf8),
              let identity = try? JSONDecoder().decode(DeviceHubControllerIdentity.self, from: data),
              identity.isValid else {
            return nil
        }
        return identity
    }

    @discardableResult
    func saveDeviceHubControllerIdentity(
        _ identity: DeviceHubControllerIdentity,
        for key: String = PhoneSecretStore.deviceHubControllerIdentityKey
    ) -> Bool {
        guard let data = try? JSONEncoder().encode(identity),
              let json = String(data: data, encoding: .utf8) else {
            return false
        }
        return set(json, for: key)
    }

    func loadOrCreateDeviceHubControllerIdentity(
        for key: String = PhoneSecretStore.deviceHubControllerIdentityKey
    ) -> DeviceHubControllerIdentity {
        if let existing = loadDeviceHubControllerIdentity(for: key) {
            return existing
        }
        let created = DeviceHubControllerIdentity.generate()
        _ = saveDeviceHubControllerIdentity(created, for: key)
        return created
    }

    func loadDeviceHubTargetRecord(
        for key: String = PhoneSecretStore.deviceHubTargetRecordKey
    ) -> DeviceHubTargetRecord? {
        guard let json = get(key), let data = json.data(using: .utf8),
              let record = try? JSONDecoder().decode(DeviceHubTargetRecord.self, from: data),
              record.isValid else {
            return nil
        }
        return record
    }

    @discardableResult
    func saveDeviceHubTargetRecord(
        _ record: DeviceHubTargetRecord,
        for key: String = PhoneSecretStore.deviceHubTargetRecordKey
    ) -> Bool {
        guard let data = try? JSONEncoder().encode(record),
              let json = String(data: data, encoding: .utf8) else {
            return false
        }
        return set(json, for: key)
    }

    @discardableResult
    func removeDeviceHubTargetRecord(
        for key: String = PhoneSecretStore.deviceHubTargetRecordKey
    ) -> Bool {
        remove(key)
    }
}
