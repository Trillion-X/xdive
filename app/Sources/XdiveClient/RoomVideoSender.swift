// Live video from the Mac app to each person in a room (R1). One WebRTC connection per person, sent
// straight to them. The rules follow show/viewer.js: the lower actor id opens each pair, every offer and
// answer is checked before it is applied, and a picture goes only on a connection whose answer was checked.
// Cursors and drawings ride the same connections (room-messages.md); the service seals and opens them.

import AppKit
import enum CaptureTheScreen.MacCaptureError
import CoreGraphics
import CoreVideo
import CryptoKit
import Foundation
import XdiveCore
import WebRTC
import enum XdiveCore.RoomDataSeal
import XdiveRoomKit

// MARK: - Signing (matches signSdpMessage and verifySdpMessage in do-work/e2ee_crypto.mjs)

/// One offer or answer. An answer names the offer it answers by that offer's signature.
public struct RoomSdpMessage: Equatable, Sendable {
    public let roomID: String
    public let fromActor: String
    public let toActor: String
    public let direction: String
    public let kind: String
    public let connID: String
    public let offerSig: String?
    public let sdp: String
}

public enum RoomSdpError: Error, Equatable, Sendable {
    case badField
    case badFingerprint
    case missingSignature
    case badSignature
    case reflected
    case notForMe
    case answerToOtherOffer
    case badKey
}

public enum RoomSdpSigner {
    /// The signed text: a JSON array of the eight fields, written as JSON.stringify writes it.
    static func transcript(_ message: RoomSdpMessage) -> Data {
        let text = [
            message.roomID.trimmingCharacters(in: .whitespacesAndNewlines),
            message.fromActor,
            message.toActor,
            message.direction,
            message.kind,
            message.connID,
        ].map(jsonString) + [message.offerSig.map(jsonString) ?? "null", jsonString(message.sdp)]
        return Data(("[" + text.joined(separator: ",") + "]").utf8)
    }

    /// Signs an offer or answer. Refuses anything the JavaScript signer would refuse.
    public static func sdpSignature(_ message: RoomSdpMessage, rootKey: String) throws -> String {
        try checkFields(message)
        let key = try signingKey(rootKey: rootKey, roomID: message.roomID)
        return RoomFragmentLink.base64URLEncode(Data(HMAC<SHA256>.authenticationCode(for: transcript(message), using: key)))
    }

    /// Checks an offer or answer before its SDP is applied. A missing or changed signature is refused,
    /// and so is an answer to any offer other than the one this side sent and still waits on.
    public static func verify(
        _ message: RoomSdpMessage,
        sdpSig: String?,
        expectOfferSig: String?,
        selfActor: String,
        rootKey: String
    ) throws {
        guard let sdpSig, !sdpSig.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw RoomSdpError.missingSignature
        }
        guard message.fromActor != selfActor else { throw RoomSdpError.reflected }
        guard message.toActor == selfActor else { throw RoomSdpError.notForMe }
        try checkFields(message)
        if message.direction == "answer", message.offerSig != expectOfferSig {
            throw RoomSdpError.answerToOtherOffer
        }
        let key = try signingKey(rootKey: rootKey, roomID: message.roomID)
        guard let presented = RoomFragmentLink.base64URLDecode(sdpSig.trimmingCharacters(in: .whitespacesAndNewlines)),
              HMAC<SHA256>.isValidAuthenticationCode(presented, authenticating: transcript(message), using: key) else {
            throw RoomSdpError.badSignature
        }
    }

    static func checkFields(_ message: RoomSdpMessage) throws {
        func blank(_ text: String) -> Bool {
            text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        guard message.direction == "offer" || message.direction == "answer",
              message.kind == "p2p" || message.kind == "forwarded" else {
            throw RoomSdpError.badField
        }
        guard !blank(message.fromActor), !blank(message.toActor), !blank(message.connID) else {
            throw RoomSdpError.badField
        }
        guard message.direction == "offer" || !(message.offerSig ?? "").isEmpty else {
            throw RoomSdpError.badField
        }
        try checkFingerprints(message.sdp)
    }

    /// Every DTLS fingerprint line must be in the one standard form (lower-case algorithm, upper-case hex). At least one is needed.
    static func checkFingerprints(_ sdp: String) throws {
        let lines = sdp.components(separatedBy: "\n").map { $0.hasSuffix("\r") ? String($0.dropLast()) : $0 }
        var standard = 0
        for line in lines where line.range(of: "^\\s*a\\s*=\\s*fingerprint", options: [.regularExpression, .caseInsensitive]) != nil {
            guard line.range(of: "^a=fingerprint:(sha-256|sha-384|sha-512) ([0-9A-F]{2}(:[0-9A-F]{2})+)$", options: .regularExpression) != nil else {
                throw RoomSdpError.badFingerprint
            }
            standard += 1
        }
        guard standard > 0 else { throw RoomSdpError.badFingerprint }
    }

    static func signingKey(rootKey: String, roomID: String) throws -> SymmetricKey {
        guard let root = RoomFragmentLink.base64URLDecode(rootKey.trimmingCharacters(in: .whitespacesAndNewlines)), root.count == 32 else {
            throw RoomSdpError.badKey
        }
        return HKDF<SHA256>.deriveKey(
            inputKeyMaterial: SymmetricKey(data: root),
            salt: Data(roomID.trimmingCharacters(in: .whitespacesAndNewlines).utf8),
            info: Data("xdive-sdp-sign-v2".utf8),
            outputByteCount: 32
        )
    }

    /// JSON.stringify for one string, so the signed text is the same bytes as the browser's.
    static func jsonString(_ text: String) -> String {
        var out = "\""
        for scalar in text.unicodeScalars {
            switch scalar {
            case "\"": out += "\\\""
            case "\\": out += "\\\\"
            case "\u{08}": out += "\\b"
            case "\u{0C}": out += "\\f"
            case "\n": out += "\\n"
            case "\r": out += "\\r"
            case "\t": out += "\\t"
            default:
                if scalar.value < 0x20 {
                    out += String(format: "\\u%04x", scalar.value)
                } else {
                    out.unicodeScalars.append(scalar)
                }
            }
        }
        return out + "\""
    }
}

// MARK: - Offers (matches SdpOfferLedger in do-work/e2ee_crypto.mjs)

/// Network addresses that arrive before the connection they are for. They travel separately from the offer and can
/// overtake it. Thrown away, two people behind home routers may never find each other.
struct RoomEarlyAddresses<Address> {
    static var mostPeople: Int { 32 }
    static var mostEach: Int { 64 }
    private var held: [(person: String, session: String?, addresses: [Address])] = []

    mutating func hold(_ address: Address, from person: String, session: String?) {
        if let at = held.firstIndex(where: { $0.person == person }) {
            // A page that reloaded has new addresses; those of its earlier session lead nowhere.
            if held[at].session != session { held[at] = (person, session, []) }
            if held[at].addresses.count < Self.mostEach { held[at].addresses.append(address) }
        } else {
            if held.count >= Self.mostPeople { held.removeFirst() }
            held.append((person, session, [address]))
        }
    }

    /// Hands over what was held for this person's connection, once.
    mutating func take(from person: String, session: String?) -> [Address] {
        guard let at = held.firstIndex(where: { $0.person == person && $0.session == session }) else { return [] }
        return held.remove(at: at).addresses
    }

    mutating func forget(_ person: String) { held.removeAll { $0.person == person } }
}

/// The offers seen on each connection. An offer counts as used only once its answer exists.
struct RoomOfferLedger {
    enum Verdict: Equatable { case process, resend, busy }
    enum Failure: Error, Equatable { case replayed, connectionEnded }

    private struct Entry {
        var current: String?
        var answer: [String: Any]?
        var inFlight = false
        var earlier: Set<String> = []
    }

    private var entries: [String: Entry] = [:]
    /// Closed connection ids stay for replay rejection (signed offers carry no expiry).
    private var closed: Set<String> = []

    var openEntryCount: Int { entries.count }

    mutating func admit(_ connID: String, _ sig: String) throws -> Verdict {
        if closed.contains(connID) { throw Failure.connectionEnded }
        var entry = entries[connID] ?? Entry()
        defer { entries[connID] = entry }
        if sig == entry.current {
            if entry.answer != nil { return .resend }
            if entry.inFlight { return .busy }
            entry.inFlight = true
            return .process
        }
        if entry.earlier.contains(sig) { throw Failure.replayed }
        if let current = entry.current { entry.earlier.insert(current) }
        entry.current = sig
        entry.answer = nil
        entry.inFlight = true
        return .process
    }

    func answer(_ connID: String, _ sig: String) -> [String: Any]? {
        guard let entry = entries[connID], entry.current == sig else { return nil }
        return entry.answer
    }

    mutating func finish(_ connID: String, _ sig: String, answer: [String: Any]) {
        guard var entry = entries[connID], entry.current == sig else { return }
        entry.answer = answer
        entry.inFlight = false
        entries[connID] = entry
    }

    mutating func abandon(_ connID: String, _ sig: String) {
        guard var entry = entries[connID], entry.current == sig else { return }
        entry.inFlight = false
        entries[connID] = entry
    }

    mutating func close(_ connID: String) {
        entries.removeValue(forKey: connID)
        closed.insert(connID)
    }
}

// MARK: - Rules (no WebRTC here, so they are tested directly)

enum RoomLinkState: Equatable {
    case new, connecting, connected, disconnected, failed, closed
}

struct RoomLinkSnapshot: Equatable {
    var session: String?
    var state: RoomLinkState
    var haveLocalOffer: Bool
    /// Long enough ago that it should have connected by now.
    var isOld = false
}

/// Which window a window share is of. The owner's choice is a window id; a name is never used to pick one.
public enum RoomWindowChoice {
    /// The windows the owner can pick: governed generically by `WindowPolicyStore` (zero hardcoded xDive-only exclusion).
    public static func isShareable(_ window: ActorSurfaceWindowCandidate, ownBundleID: String?, policy: WindowPolicyStore = .shared) -> Bool {
        let target = WindowPolicyTarget.forApp(bundleID: window.bundleIdentifier, appName: window.appName, windowTitle: window.title, windowID: UInt64(window.windowID))
        return policy.maySee(target: target, actorScope: "share")
    }

    /// The saved choice once the list is read again. Only a window share has window choices: any other scope keeps its
    /// choice, and a window choice is cleared when its window is no longer in the list.
    public static func choiceAfterRefresh(scopeID: String, chosen: String, windows: [ActorSurfaceWindowCandidate]) -> String {
        guard scopeID == "window", !chosen.isEmpty else { return chosen }
        return windows.contains(where: { String($0.windowID) == chosen }) ? chosen : ""
    }

    /// The picked window, or nil when it is gone or hidden by `WindowPolicyStore`. Never another window.
    static func pick(_ chosen: String, in windows: [ActorSurfaceWindowCandidate], excludingBundleID own: String?, policy: WindowPolicyStore = .shared) -> ActorSurfaceWindowCandidate? {
        guard let id = CGWindowID(chosen), let window = windows.first(where: { $0.windowID == id }) else { return nil }
        guard isShareable(window, ownBundleID: own, policy: policy) else { return nil }
        return window
    }
}

enum RoomPeerRules {
    /// The lower actor id opens the pair, as `selfId < remoteId` in viewer.js. Compared byte by byte.
    static func opensPair(selfID: String, remoteID: String) -> Bool {
        Array(selfID.utf8).lexicographicallyPrecedes(Array(remoteID.utf8))
    }

    /// A failed connection that did not recover after its restart: only the side that opens the pair starts a new one.
    static let failureGrace: TimeInterval = 8
    static func reconnectsAfterFailure(opensPair: Bool) -> Bool { opensPair }

    /// While a computer slept, the others closed their side of the connection, and nothing brings that one back. So when it
    /// worked once, is down, and a call on it gets no answer, the side that opens the pair starts a new one.
    static func startsAfresh(opensPair: Bool, worked: Bool, state: RTCPeerConnectionState, unanswered: Bool) -> Bool {
        opensPair && worked && unanswered && state != .connected
    }

    enum OfferAction: Equatable { case apply, ignore }

    /// Offers that cross. The impolite side ignores the other's offer; the polite side applies it.
    static func offerAction(polite: Bool, makingOffer: Bool, stable: Bool) -> OfferAction {
        let collision = makingOffer || !stable
        return !polite && collision ? .ignore : .apply
    }

    enum ConnectionChoice: Equatable { case open, use, refuse, replace }

    /// Which connection an incoming offer belongs to (offerConnectionAction in e2ee_crypto.mjs). An offer for
    /// another connection of the same session never ends a working one; it replaces only a dead one or a new session.
    static func connectionChoice(current: (connectionID: String, session: String?, connected: Bool)?,
                                 connectionID: String, session: String?) -> ConnectionChoice {
        guard let current else { return .open }
        if current.connectionID == connectionID && current.session == session { return .use }
        if current.session == session && current.connected { return .refuse }
        return .replace
    }

    enum Announce: Equatable { case connect, restartIce, offerAgain, nothing }

    /// A person joined, or is listed in a snapshot (announcePeer in viewer.js).
    static func announce(opensPair: Bool, current: RoomLinkSnapshot?, peerSession: String?) -> Announce {
        if let current, current.session == peerSession, current.state != .closed {
            // One opened while the house had no internet found no way out, and never looks for one again by itself.
            if current.state == .failed || current.state == .disconnected || (current.state != .connected && current.isOld) { return .restartIce }
            return current.haveLocalOffer ? .offerAgain : .nothing
        }
        return opensPair ? .connect : .nothing
    }

    /// The picture goes only on a connection whose answer has been checked.
    static func pictureSender<Track>(verified: Bool, track: Track?) -> Track? {
        verified ? track : nil
    }
}

/// ScreenCaptureKit sends nothing while the screen is still, so the newest picture is sent again
/// every half second, and at once for a person who has just connected.
struct StillPicturePacer {
    static let interval: TimeInterval = 0.5
    private var lastSent: TimeInterval?

    func isDue(now: TimeInterval) -> Bool {
        guard let lastSent else { return true }
        return now - lastSent >= Self.interval
    }

    mutating func noteSent(now: TimeInterval) {
        lastSent = now
    }

    mutating func sendNext() {
        lastSent = nil
    }
}

protocol RoomLinkClosing: AnyObject {
    func closeLink()
}

/// The open connections, one per person. Replacing or removing one closes it; closeAll closes every one.
struct RoomLinkTable<Link: RoomLinkClosing> {
    private(set) var links: [String: Link] = [:]

    subscript(id: String) -> Link? {
        links[id]
    }

    var values: [Link] {
        Array(links.values)
    }

    mutating func replace(_ id: String, with link: Link) {
        links.updateValue(link, forKey: id)?.closeLink()
    }

    mutating func remove(_ id: String) {
        links.removeValue(forKey: id)?.closeLink()
    }

    mutating func closeAll() {
        let all = Array(links.values)
        links.removeAll()
        for link in all { link.closeLink() }
    }
}

/// Where the shared screen or window is on the desktop, in points, and how many pixels the stream holds.
struct RoomSurfaceBounds: Equatable {
    let originX: Int
    let originY: Int
    let widthPt: Int
    let heightPt: Int
    let backingScale: Double
    let streamW: Int
    let streamH: Int

    var frame: CGRect { CGRect(x: originX, y: originY, width: widthPt, height: heightPt) }

    var dictionary: [String: Any] {
        [
            "origin_x": originX,
            "origin_y": originY,
            "width_pt": widthPt,
            "height_pt": heightPt,
            "backing_scale": backingScale,
            "stream_w": streamW,
            "stream_h": streamH,
        ]
    }
}

// MARK: - Room transport

/// The room is closed, or this person is no longer in it.
public struct RoomVideoRoomGone: Error, Equatable, Sendable {
    public init() {}
}

/// The room's shared link has reached its visitor limit.
public struct RoomVideoRoomFull: Error, Equatable, Sendable {
    public init() {}
}

/// The room's HTTP and event routes. The app uses URLSessionRoomVideoTransport; tests use their own.
public protocol RoomVideoRoomTransport: Sendable {
    /// One JSON call with the host token as a Bearer header. 403, 404 and 410 throw RoomVideoRoomGone.
    func call(origin: URL, method: String, path: String, token: String, body: [String: Any]?) async throws -> [String: Any]
    /// Reads the room's event stream until it ends. onOpen runs once the stream answers; onEvent runs for each event, in order.
    func readEvents(
        origin: URL,
        roomID: String,
        token: String,
        onOpen: @escaping @Sendable () -> Void,
        onEvent: @escaping @Sendable (String, [String: Any]) -> Void
    ) async throws
}

public struct URLSessionRoomVideoTransport: RoomVideoRoomTransport {
    public init() {}

    public func call(origin: URL, method: String, path: String, token: String, body: [String: Any]?) async throws -> [String: Any] {
        var request = URLRequest(url: try Self.url(origin, path))
        request.httpMethod = method
        request.timeoutInterval = 10
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        if let body {
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
        }
        let (data, response) = try await URLSession.shared.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        if status == 429 { throw RoomVideoRoomFull() }
        if [403, 404, 410].contains(status) { throw RoomVideoRoomGone() }
        guard (200..<300).contains(status) else { throw URLError(.badServerResponse) }
        return (try JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
    }

    public func readEvents(
        origin: URL,
        roomID: String,
        token: String,
        onOpen: @escaping @Sendable () -> Void,
        onEvent: @escaping @Sendable (String, [String: Any]) -> Void
    ) async throws {
        let id = roomID.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? roomID
        var request = URLRequest(url: try Self.url(origin, "rooms/\(id)/events"))
        // The server says something every fifteen seconds. Two of those missed is a line that is gone, after a sleep for example.
        request.timeoutInterval = 35
        request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        let (bytes, response) = try await URLSession.shared.bytes(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        if status == 429 { throw RoomVideoRoomFull() }
        if [403, 404, 410].contains(status) { throw RoomVideoRoomGone() }
        guard (200..<300).contains(status) else { throw URLError(.badServerResponse) }
        onOpen()
        var parser = RoomEventStreamParser()
        // Bytes, not lines: AsyncBytes.lines drops the blank lines that end each event.
        for try await byte in bytes {
            guard let event = parser.accept(byte) else { continue }
            if let json = (try? JSONSerialization.jsonObject(with: Data(event.data.utf8))) as? [String: Any] {
                onEvent(event.name, json)
            }
        }
    }

    static func url(_ origin: URL, _ path: String) throws -> URL {
        guard let url = URL(string: path, relativeTo: origin) else { throw URLError(.badURL) }
        return url
    }
}

/// The service side of the room: the app hands it what friends sent and what it saw, and the service's
/// answers go back through the same call. Names are in protocol/xdive-protocol.v1.json.
public typealias RoomServiceSink = @Sendable ([String: Any]) async -> Void

/// A person's webrtc event, with the share it arrived in.
enum RoomPersonWork: Sendable {
    case signal(UUID, RoomEvent)
    case connect(UUID, String, String?, Duration)
}

struct RoomEvent: @unchecked Sendable {
    let stream: UUID
    let name: String
    let data: [String: Any]
}

struct RoomDataChannel {
    let label: String
    let ordered: Bool
    let maxRetransmits: Int32
}

// MARK: - Sender

public enum ControlRequestReceiptState: String, Equatable, Sendable {
    case idle
    case sending
    case delivered
    case declined
    case expired
    case cancelled
    case failed

    fileprivate var isPending: Bool { self == .sending || self == .delivered }
}

public struct ControlRequestReceipt: Equatable, Sendable {
    public let surfaceID: String
    public let state: ControlRequestReceiptState
    public let reason: String?
    public let updatedAt: Date
}

/// This Mac in one room: it opens the room and sends its picture to each person (`start`), or joins someone's room from
/// their link and receives (`join`). Capture is the existing ScreenCaptureKit backend; the pixel buffer goes to WebRTC as it is.
@MainActor
public final class RoomVideoSender {
    public struct Target: @unchecked Sendable {
        public let signalOrigin: URL
        public let roomID: String
        public let surfaceID: String
        public let actorID: String
        public let hostToken: String
        public let e2eeKey: String
        public let scopeID: String
        public let scopeTarget: String?
        /// The surface as it was published to the service. Its bounds are re-sent when the window or display moves.
        public let surface: [String: Any]
        /// What the owner keeps out of a whole-screen share. Empty: the picture is the whole screen, as before.
        public let keepOut: ScreenKeepOutInputs

        public init(
            signalOrigin: URL,
            roomID: String,
            surfaceID: String,
            actorID: String,
            hostToken: String,
            e2eeKey: String,
            scopeID: String,
            scopeTarget: String?,
            surface: [String: Any] = [:],
            keepOut: ScreenKeepOutInputs = ScreenKeepOutInputs()
        ) {
            self.keepOut = keepOut
            self.signalOrigin = signalOrigin
            self.roomID = roomID
            self.surfaceID = surfaceID
            self.actorID = actorID
            self.hostToken = hostToken
            self.e2eeKey = e2eeKey
            self.scopeID = scopeID
            self.scopeTarget = scopeTarget
            self.surface = surface
        }
    }

    /// What onStopped says when the room is closed or this person was removed from it.
    public static let roomClosed = "room closed"
    /// What onStopped says when the room's shared link is full.
    public static let roomFull = "room full"
    /// What it says when macOS gives no picture of the shared display any more.
    public static let noPicture = "no picture"
    /// How long after macOS ended a recording it is asked for again.
    var retryGap = 1.0
    /// What has to be hidden on this screen.
    var mask = SecureFieldMask.shared
    /// The longer side of the picture, in pixels, at most. Shown at the real size up to this.
    public static let maxEdgePx = 3840
    /// Pictures a second. The screen is captured no faster than this.
    public static let maxFPS = 120
    /// The room's video setting, `max_bitrate_bps` in surface-policies.json (60 Mbps). Used when the row lacks it.
    public static let rowMaxBitrateBps = 60_000_000
    /// A cursor waits while more than this is still queued on its channel; the newest one then replaces it.
    private static let cursorBacklogBytes: UInt64 = 2_048

    private static let isReady: Bool = {
        // A friend's connection can close while something is written to it, as when this Mac wakes. macOS ends a program for that,
        // without a crash report, unless it says that it doesn't want to be. Programs it starts are not touched by this.
        signal(SIGPIPE, SIG_IGN)
        // Every picture is shown as soon as it is there. By itself WebRTC waits, so that they come more evenly.
        let atOnce = "min_ms:0,max_ms:0"
        RTCInitFieldTrialDictionary(["WebRTC-ForceSendPlayoutDelay": atOnce, "WebRTC-ForcePlayoutDelay": atOnce,
                                    // Its newer guess from what gets lost keeps a line slow for many seconds after it was gone for a moment.
                                    "WebRTC-Bwe-LossBasedBweV2": "Enabled:false",
                                    // It measures a line that was almost gone also while no picture goes over it (see RoomLine).
                                    "WebRTC-Bwe-ProbingBehavior": "min_packet_size:0"])
        return RTCInitializeSSL()
    }()

    public private(set) var isRunning = false
    /// Where room messages and surface updates go. The view sets it to the service's call.
    public var service: RoomServiceSink = { _ in }
    /// Room frames (room.message.in, room.person.left) go to the owner's web socket through this, not the control socket.
    public var frameSink: @Sendable (RoomFrame) -> Void = { _ in }
    /// The most bits per second each person's video may take; a slow connection goes below it by itself.
    /// nil leaves WebRTC's own 2.5 Mbps, which drops a third of the pictures at 1080p. Only measurements use nil.
    public var maxBitrateBps: Int? = rowMaxBitrateBps
    /// What a new connection is taken to manage before WebRTC has measured it, a moment later. nil: WebRTC's own low start.
    public var startBitrateBps: Int? = 2_000_000

    /// Where the shared window or display is now, in the points all screens share: at once if known, then on each change.
    public var onSurfaceMoved: (@MainActor (CGRect) -> Void)? {
        didSet { if let first = target.flatMap({ shares[$0.surfaceID]?.bounds }) { onSurfaceMoved?(first.frame) } }
    }

    private let captureBackend: any ActorSurfaceBufferCaptureBackend
    private let room: any RoomVideoRoomTransport
    private let factory: RTCPeerConnectionFactory
    /// Proves that this Mac is the host its links name. Read off the main thread, once.
    private var personKey: Task<RoomPersonKey?, Never>
    private let guestKeys: URL?

    private var run: UUID?
    private var target: Target?
    private var activeToken = ""
    private var onStopped: (@Sendable (String) -> Void)?
    private var selfID = ""
    /// The host, and the key they must prove to hold: only when this Mac joined from a link that names it.
    private var hostID: String?
    private var hostFingerprint: String?
    private struct RosterMember: Equatable {
        var session: String?
        var joinedAt: Double?
    }

    // A new visit can arrive with an earlier timestamp. Its messages wait for
    // the server's roster, independently of work cancelled on the old visit.
    private final class VisitCheck {
        let session: String
        var held: [RoomEvent] = []
        var task: Task<Void, Never>?
        init(_ session: String) { self.session = session }
    }

    /// The room answered: this Mac is in it.
    public var ready: Bool { !selfID.isEmpty && roster[selfID] != nil }
    /// How long a share or a voice waits for that. Much later a screen that shows up would be a surprise.
    var readyWait = 10.0
    /// A share that still waits is in no list. From these it reads that everything was stopped, or that something else is kept out now.
    private var stops = 0, choices = 0, newestKeepOut = ScreenKeepOutInputs()
    /// One ordered queue per person for their offers, answers and candidates (see receive).
    private lazy var personQueues = RoomKeyedQueues<RoomPersonWork> { [weak self] work in
        switch work {
        case let .signal(run, event):
            await self?.handleWebRTC(event, run: run)
        case let .connect(run, id, session, delay):
            if delay > .zero { try? await Task.sleep(for: delay) }
            guard !Task.isCancelled, let self, self.run == run, self.isCurrentPeer(id, session: session) else { return }
            await self.freshWays()
            guard !Task.isCancelled, self.run == run, self.isCurrentPeer(id, session: session) else { return }
            self.reconnect(id, session: session)
        }
    }
    private var eventContinuation: AsyncStream<RoomEvent>.Continuation?
    private var eventsTask: Task<Void, Never>?
    private var joinTask: Task<Void, Never>?
    private var roomTask: Task<Void, Never>?
    /// The wait before the event stream is opened again. Reset to 0.25 s each time a stream opens.
    private var reconnectWait: Double = 0.25
    private var keepaliveTask: Task<Void, Never>?
    private(set) var links = RoomLinkTable<RoomViewerLink>()
    private var eventStream: UUID?
    // Audio needs a live snapshot of the visit that joined. Ordinary room
    // signaling still consumes queued events across stream boundaries.
    private var audioVisit: String?
    private var membershipConfirmed = false
    /// Everyone currently confirmed in this room (including self once confirmed), by actor id. Absent != nil-session.
    private var roster: [String: RosterMember] = [:]
    private var visitChecks: [String: VisitCheck] = [:]
    /// Display names from the room's list, by actor id. Dropped when the person leaves or is removed.
    private var names: [String: String] = [:]
    /// People removed from this share. Cleared only by allowAgain, never by a room message.
    var refused: Set<String> = []
    private var offers = RoomOfferLedger()
    private var earlyAddresses = RoomEarlyAddresses<RTCIceCandidate>()
    private var iceServers: [RTCIceServer] = []
    private var iceTransportPolicy: RTCIceTransportPolicy = .all
    private var waysGoodUntil = Date.distantPast
    private var askingForWays: Task<Void, Never>?
    private var relayWaiters: [UUID: AsyncStream<Void>.Continuation] = [:]
    var relayWaiterCount: Int { relayWaiters.count }
    private var dataChannels: [RoomDataChannel] = RoomVideoSender.parseDataChannels(nil)
    /// The screens this Mac shares in this room, by surface id. A host starts with one; a guest with none.
    private(set) var shares: [String: RoomSharedScreen] = [:]
    private var tickCount = 0
    public init(
        captureBackend: any ActorSurfaceBufferCaptureBackend = ScreenCaptureKitSurfaceBackend.shared,
        room: any RoomVideoRoomTransport = URLSessionRoomVideoTransport(),
        personKeyFile: URL? = nil,
        guestKeys: URL? = nil
    ) {
        _ = Self.isReady
        self.guestKeys = guestKeys
        personKey = Task.detached { personKeyFile.flatMap { try? RoomPersonKey.kept(in: $0) } }
        self.captureBackend = captureBackend
        self.room = room
        self.factory = RTCPeerConnectionFactory(
            encoderFactory: SharedVideoEncoder(),
            decoderFactory: VideoDecoders()
        )
    }

    /// Starts capture and the room. Returns false, and sends nothing, when there is no key, passwords can't be hidden, or the
    /// chosen screen or app is not there.
    public func start(target: Target, onStopped: @escaping @Sendable (String) -> Void) async -> Bool {
        guard !target.e2eeKey.isEmpty else { return false }
        stop()
        let run = UUID()
        self.run = run
        self.target = target
        self.activeToken = target.hostToken
        self.onStopped = onStopped
        isRunning = true
        let started = await capture(target.surfaceID, scopeID: target.scopeID, scopeTarget: target.scopeTarget, keepOut: target.keepOut) { [weak self] why in
            self?.end(run, because: why)
        }
        guard run == self.run else { return false }
        guard started else {
            stop()
            return false
        }
        openRoom(target, run: run)
        return true
    }

    /// Whoever presses Share or Talk right after joining is a little early, so this waits for the room.
    /// False when it doesn't answer, or when it ended or everything was stopped meanwhile.
    public func isReadySoon() async -> Bool {
        let asked = run, until = Date().addingTimeInterval(readyWait), stopped = stops
        var isTheSame: Bool { isRunning && asked == run && stopped == stops && !Task.isCancelled }
        while isTheSame, !ready, Date() < until { try? await Task.sleep(for: .milliseconds(20)) }
        return isTheSame && ready
    }

    /// Shares one more window or display in the room this Mac is in, as its host or as a guest who may draw.
    /// nil, and nothing is sent, when it is not there or the room does not take it. Otherwise its surface id.
    public func share(scopeID: String, scopeTarget: String?, title: String, keepOut: ScreenKeepOutInputs = ScreenKeepOutInputs(),
                      onEnded: @escaping @MainActor (String) -> Void) async -> String? {
        let chosen = choices
        guard await isReadySoon(), mayPoint || !isGuest, let target, let run else { return nil }
        let keepOut = scopeID == "window" || chosen == choices ? keepOut : newestKeepOut
        let id = "surf-\(UUID().uuidString.prefix(8).lowercased())"
        let started = await capture(id, scopeID: scopeID, scopeTarget: scopeTarget, keepOut: keepOut) { [weak self] why in
            self?.stopSharing(id)
            onEnded(why)
        }
        // Stopped while it was starting.
        guard started, run == self.run, shares[id] != nil else { return nil }
        do {
            _ = try await post(target, "surfaces", ["surface_id": id, "kind": scopeID == "window" ? "window" : "display", "title": title, "acl_mode": "draw"])
        } catch {
            stopSharing(id)
            return nil
        }
        // Stopped, or the room ended, while the room was being told.
        guard run == self.run, shares[id] != nil else { return nil }
        if isGuest { others.mine = Set(shares.keys) }
        for link in links.values where link.checked { ensureVideoSenders(link) }
        return id
    }

    /// Stops every one of this Mac's screens, also one that is still starting or waits for the room. The room goes on.
    public func stopSharing() {
        stopComputerAudio()
        stops += 1
        shares.keys.forEach(stopSharing)
    }

    /// Stops one of this Mac's screens. The room goes on.
    public func stopSharing(_ surfaceID: String) {
        guard let share = shares.removeValue(forKey: surfaceID) else { return }
        share.stop()
        controlSurfaceEnded(surfaceID)
        if shares.isEmpty { stopComputerAudio() }
        if isGuest { others.mine = Set(shares.keys) }
        for link in links.values {
            if let sender = link.videoSenders.removeValue(forKey: surfaceID) {
                _ = link.pc.removeTrack(sender)
                link.needsNegotiation = true
            }
        }
        guard let target else { return }
        let room = self.room, token = activeToken
        Task { _ = try? await room.call(origin: target.signalOrigin, method: "DELETE", path: Self.path(target, "surfaces/\(surfaceID)"), token: token, body: nil) }
    }

    /// Kept in `shares` from the start, so a stop or a keep-out choice made while the capture starts reaches it.
    private func capture(_ id: String, scopeID: String, scopeTarget: String?, keepOut: ScreenKeepOutInputs,
                         onEnded: @escaping @MainActor (String) -> Void) async -> Bool {
        let share = RoomSharedScreen(surfaceID: id, keepOut: keepOut, factory: factory, backend: captureBackend, mask: mask, retryGap: retryGap,
                                     onCaptureInterrupted: { [weak self] in self?.controlSurfaceEnded(id) }, onEnded: onEnded)
        shares[id] = share
        let started = await share.start(actorID: isGuest ? selfID : target?.actorID ?? "", scopeID: scopeID, scopeTarget: scopeTarget)
        if !started, shares[id] === share { shares[id] = nil }
        return started
    }

    /// Joins the room this link opens. Nothing of this Mac is shown; the others' screens arrive in `onScreens`.
    public func join(_ link: RoomFragmentLink, onStopped: @escaping @Sendable (String) -> Void) {
        stop()
        controlRequestReceipts.removeAll()
        let run = UUID()
        self.run = run
        let target = Target(
            signalOrigin: link.origin, roomID: link.roomID, surfaceID: "", actorID: "", hostToken: link.token,
            e2eeKey: link.keyBase64URL, scopeID: "", scopeTarget: nil
        )
        self.target = target
        self.activeToken = target.hostToken
        self.onStopped = onStopped
        hostFingerprint = link.hostFingerprint
        personKey = Task.detached { [guestKeys] in
            guard let guestKeys, let host = link.hostFingerprint else { return nil }
            return try? RoomPersonKey.kept(for: host, in: guestKeys)
        }
        isRunning = true
        openRoom(target, run: run)
    }

    /// The owner's keep-out choice for every whole screen they share here.
    public func setKeepOut(_ inputs: ScreenKeepOutInputs) {
        (choices, newestKeepOut) = (choices + 1, inputs)
        for share in shares.values { share.setKeepOut(inputs) }
    }

    /// Ends capture, the room connection and every connection. Nothing is sent after this.
    public func stop() {
        if !isGuest, let roomID = target?.roomID { onControlRoomInterrupted?(roomID) }
        stopComputerAudio()
        others.clear()
        (isTalking, voice, drawn) = (false, nil, [])
        names.removeAll()
        earlyAddresses = RoomEarlyAddresses()
        run = nil
        isRunning = false
        target = nil
        activeToken = ""
        onStopped = nil
        shares.values.forEach { $0.stop() }
        shares = [:]
        eventStream = nil
        membershipConfirmed = false
        audioVisit = nil
        roster.removeAll()
        for check in visitChecks.values { check.task?.cancel() }
        visitChecks.removeAll()
        joinTask?.cancel()
        joinTask = nil
        eventContinuation?.finish()
        eventContinuation = nil
        eventsTask?.cancel()
        eventsTask = nil
        roomTask?.cancel()
        roomTask = nil
        keepaliveTask?.cancel()
        keepaliveTask = nil
        personQueues.cancelAll()
        links.closeAll()
        tellScreens()
        refused = []
        offers = RoomOfferLedger()
        selfID = ""
        hostID = nil
        hostFingerprint = nil
        mayPoint = false
        controlRequestAttempts.removeAll()
        setControlApproval(false)
        for receipt in controlRequestReceipts.values where receipt.state.isPending {
            updateControlRequestReceipt(on: receipt.surfaceID, to: .failed, reason: "Disconnected from room")
        }
        iceServers = []
        waysGoodUntil = .distantPast
        askingForWays?.cancel()
        finishRelayRequest()
        tickCount = 0
    }

    /// What the sender counts for the measurement: pictures in and handed to WebRTC, and each connection's outbound video stats.
    public func statsSnapshot() async -> [String: Any] {
        var snapshot: [String: Any] = [:]
        if let counts = shares.values.first?.counts() {
            snapshot["pushed"] = counts.pushed
            snapshot["handed"] = counts.handed
        }
        var connections: [[String: Any]] = []
        for link in links.values {
            let report: RTCStatisticsReport = await withCheckedContinuation { continuation in
                link.pc.statistics { continuation.resume(returning: $0) }
            }
            var entry: [String: Any] = ["id": link.remoteID]
            for stat in report.statistics.values where stat.type == "outbound-rtp" {
                for (key, value) in stat.values { entry[key] = value }
            }
            connections.append(entry)
        }
        snapshot["connections"] = connections
        return snapshot
    }

    // MARK: Pictures

    /// Every 100 ms: a still picture is sent again, queued cursors and control messages go out, and every
    /// half second the surface bounds are checked against the window or display. A line that is down is asked about at
    /// once, any other once a second.
    func tick() {
        for share in shares.values { share.resendIfDue() }
        for link in links.values where link.checked {
            flushLanes(link)
            if link.line?.isUrgent(at: Self.now()) == true || tickCount % 10 == 0 { askLine(link) }
        }
        tickCount += 1
        if tickCount % 5 == 0, let target { checkBounds(target) }
    }

    /// What this person's line carries now, and whether WebRTC is to measure it again (see RoomLine).
    private func askLine(_ link: RoomViewerLink) {
        guard link.line != nil, !link.isAsked else { return }
        link.isAsked = true
        link.pc.statistics { [weak self, weak link] report in
            let says = RoomLine.Says(report)
            Task { @MainActor in
                guard let self, let link else { return }
                link.isAsked = false
                let wasThin = link.line?.isThin
                if let (guess, most) = link.line?.burst(says, at: Self.now()) {
                    // WebRTC looks at whether answers get later or sooner only when its guess of the line changes, so that changes a little.
                    link.pc.setBitrates(start: guess * 1.01, most: most - 1)
                    link.pc.setBitrates(most: most)
                }
                if link.line.map({ $0.fell || $0.isBack }) == true { self.beginAnew(link) } else if link.line?.isThin != wasThin { self.gate(link) }
            }
        }
    }

    /// Pictures that wait for a line that is gone keep every newer one from it, for seconds after it is back. WebRTC forgets what waits
    /// when a picture is switched off, and begins with a whole one when it is on again.
    private func beginAnew(_ link: RoomViewerLink) {
        for sender in link.videoSenders.values {
            let parameters = sender.parameters
            parameters.encodings.forEach { $0.isActive = false }
            sender.parameters = parameters
        }
        gate(link)
    }

    // MARK: Surface bounds

    /// When the place or size of the host's screen on the desktop changed, the service gets it. It keeps the new bounds.
    private func checkBounds(_ target: Target) {
        guard let bounds = shares[target.surfaceID]?.newBounds() else { return }
        onSurfaceMoved?(bounds.frame)
        var spec = target.surface
        spec["bounds"] = bounds.dictionary
        spec["width"] = bounds.widthPt
        spec["height"] = bounds.heightPt
        spec["op"] = "surface_publish"
        spec["room_id"] = target.roomID
        let told = spec
        Task { @MainActor [service] in await service(told) }
    }

    /// One window's frame, read for that window alone (not the whole window list). Nil when the window is gone.
    nonisolated static func windowFrame(_ windowID: CGWindowID) -> CGRect? {
        guard let info = CGWindowListCopyWindowInfo([.optionIncludingWindow], windowID) as? [[String: Any]],
              let bounds = info.first?[kCGWindowBounds as String] as? [String: Any] else { return nil }
        return CGRect(dictionaryRepresentation: bounds as CFDictionary)
    }

    // MARK: Room

    private func openRoom(_ target: Target, run: UUID) {
        Task.detached { SharedVideoEncoder.getReady() }
        keepaliveTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(100))
                self?.tick()
            }
        }
        let (stream, continuation) = AsyncStream.makeStream(of: RoomEvent.self)
        eventContinuation = continuation
        // One event at a time, in order: an offer is applied before the answer that follows it.
        eventsTask = Task { @MainActor [weak self] in
            for await event in stream {
                guard let self else { return }
                await self.receive(event, run: run)
            }
        }
        // A listener opened before join can replay an older visit over the join snapshot.
        // The server announces us again on stream open, so offers sent in the gap are retried.
        joinTask = Task { @MainActor [weak self] in await self?.joinRoom(target, run: run) }
    }

    private func listenForRoomChanges(_ target: Target, run: UUID) {
        roomTask?.cancel()
        invalidateEventStream()
        let room = self.room
        guard let continuation = eventContinuation else { return }
        roomTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                guard let token = self?.activeToken, self?.run == run else { return }
                let stream = UUID()
                self?.eventStream = stream
                do {
                    try await room.readEvents(
                        origin: target.signalOrigin, roomID: target.roomID, token: token,
                        onOpen: { Task { @MainActor in
                            guard self?.eventStream == stream else { return }
                            self?.reconnectWait = 0.25
                        } },
                        onEvent: { name, data in
                            if Self.isRemoval(name, data) {
                                Task { @MainActor in self?.removeNow(name, data, run: run) }
                            } else {
                                continuation.yield(RoomEvent(stream: stream, name: name, data: data))
                            }
                        }
                    )
                } catch is RoomVideoRoomFull {
                    if !Task.isCancelled { self?.end(run, because: Self.roomFull) }
                    return
                } catch is RoomVideoRoomGone {
                    if !Task.isCancelled { self?.end(run, because: Self.roomClosed) }
                    return
                } catch {}
                guard let self, !Task.isCancelled, eventStream == stream else { return }
                invalidateEventStream()
                try? await Task.sleep(for: .milliseconds(Int(reconnectWait * 1000)))
                reconnectWait = min(reconnectWait * 2, 4)
            }
        }
    }

    private func invalidateEventStream() {
        if !isGuest, let roomID = target?.roomID { onControlRoomInterrupted?(roomID) }
        eventStream = nil
        membershipConfirmed = false
        for link in links.values {
            link.stopHearingComputer()
            link.advertisedSound = false
        }
        updateComputerSound()
    }

    private func joinRoom(_ target: Target, run: UUID) async {
        var attempt = 0.0
        let visitID = UUID().uuidString.lowercased()
        while run == self.run, !ready {
            do {
                let joinBody: [String: Any] = isGuest ? ["visitor_pass": true, "visit_id": visitID] : [:]
                let joined = try await room.call(
                    origin: target.signalOrigin, method: "POST", path: Self.path(target, "join"),
                    token: activeToken, body: joinBody
                )
                guard run == self.run else { return }
                // A shared pass ("link") hands back a personal pass for this visit; use it for all requests after join.
                if let visitorToken = joined["token"] as? String, !visitorToken.isEmpty, visitorToken != activeToken {
                    activeToken = visitorToken
                }
                let snapshot = joined["snapshot"] as? [String: Any] ?? [:]
                let transport = snapshot["transport"] as? [String: Any] ?? [:]
                let selfPeer = joined["peer"] as? [String: Any]
                selfID = selfPeer?["actor_id"] as? String ?? target.actorID
                audioVisit = selfPeer?["session_id"] as? String
                mayPoint = Self.mayPoint(selfPeer)
                hostID = snapshot["host_actor"] as? String
                // What the room says is the fallback for what ice-credentials gives.
                useWays(transport)
                dataChannels = Self.parseDataChannels(transport["data_channels"] as? [String: Any])
                // Legacy servers omit session_id and may not list self in snapshots; sessioned joins wait for the first authoritative snapshot.
                if audioVisit == nil, !selfID.isEmpty {
                    roster[selfID] = RosterMember(session: nil, joinedAt: Self.number(selfPeer?["joined_at"]))
                }
                listenForRoomChanges(target, run: run)
                await freshWays()
                return
            } catch is RoomVideoRoomFull {
                end(run, because: Self.roomFull)
                return
            } catch is RoomVideoRoomGone {
                end(run, because: Self.roomClosed)
                return
            } catch {
                attempt += 1
                try? await Task.sleep(for: .seconds(min(attempt, 4)))
            }
        }
    }

    private func useWays(_ given: [String: Any]) {
        if let servers = given["ice_servers"] as? [[String: Any]] { iceServers = servers.map(Self.iceServer) }
        if let policy = given["ice_transport_policy"] as? String { iceTransportPolicy = policy == "relay" ? .relay : .all }
    }

    /// The pass for the relay lasts ten minutes. One past half its life is replaced before the next connection is made or
    /// mended (as viewer.js does), so a person who comes in late still gets through. If that fails, the old one stays.
    private func freshWays() async {
        guard let target, let run else { return }
        guard !Task.isCancelled else { return }
        if askingForWays == nil {
            guard Date() >= waysGoodUntil else { return }
            waysGoodUntil = Date().addingTimeInterval(10)
            askingForWays = Task { @MainActor [weak self, room] in
                defer { if self?.run == run { self?.finishRelayRequest() } }
                guard !Task.isCancelled, self?.run == run else { return }
                do {
                    let given = try await room.call(
                        origin: target.signalOrigin, method: "GET", path: Self.path(target, "ice-credentials"),
                        token: self?.activeToken ?? target.hostToken, body: nil
                    )
                    guard let self, run == self.run else { return }
                    self.useWays(given)
                    self.waysGoodUntil = Date().addingTimeInterval((Self.number(given["ttl_seconds"]) ?? 600) / 2)
                } catch is RoomVideoRoomGone {
                    self?.end(run, because: Self.roomClosed)
                } catch {}
            }
        }
        // Each caller can stop waiting independently while other people still need the same request.
        let id = UUID()
        let (wait, signal) = AsyncStream<Void>.makeStream()
        relayWaiters[id] = signal
        defer { relayWaiters[id] = nil }
        for await _ in wait {}
    }

    private func finishRelayRequest() {
        askingForWays = nil
        for signal in relayWaiters.values { signal.finish() }
        relayWaiters.removeAll()
    }

    private func restart(_ link: RoomViewerLink) async {
        await freshWays()
        guard !Task.isCancelled, stillCurrent(link), link.pc.connectionState != .connected else { return }
        let config = link.pc.configuration
        config.iceServers = iceServers
        config.iceTransportPolicy = iceTransportPolicy
        _ = link.pc.setConfiguration(config)
        link.pc.restartIce()
        // A stable connection requests negotiation through its delegate. Only
        // an already outstanding offer needs a watch while ICE restarts.
        if link.pc.signalingState == .haveLocalOffer { offerAgain(link) }
    }

    private func receive(_ event: RoomEvent, run: UUID) async {
        guard run == self.run else { return }
        if event.name.hasPrefix("webrtc.") {
            // Each person's offers, answers and candidates run in their own ordered queue: a slow person delays nobody else.
            if let from = event.data["from_actor"] as? String, from != selfID, !refused.contains(from) {
                if let check = visitChecks[from],
                   let session = event.data["from_session"] as? String,
                   session == check.session {
                    if check.held.count < 64 { check.held.append(event) }
                } else if roster[from] != nil {
                    personQueues.submit(.signal(run, event), key: from)
                }
            }
            return
        }
        // readEvents yields into a single ordered stream for this run. EOF
        // never retracts an event that has already entered that stream.
        let data = event.data
        switch event.name {
        case "room.snapshot":
            // Publish one sound state for the whole membership change, including departures.
            applyingSnapshot = true
            defer { applyingSnapshot = false; updateComputerSound() }
            let peers = data["peers"] as? [[String: Any]] ?? []
            // Whoever left while our own line was down is not on the list, and nobody told us.
            let here = Set(peers.compactMap { $0["actor_id"] as? String })
            for id in Set(roster.keys).union(links.values.map(\.remoteID)) where id != selfID && !here.contains(id) {
                personLeft(id, session: roster[id]?.session ?? links[id]?.session)
            }
            let me = peers.first(where: { ($0["actor_id"] as? String) == selfID })
            let snapshotVisit = me?["session_id"] as? String
            membershipConfirmed = event.stream == eventStream && audioVisit != nil && snapshotVisit == audioVisit
            // A temporary outage can recover. A different local visit needs a new sharing decision.
            if event.stream == eventStream, let snapshotVisit, snapshotVisit != audioVisit, source != nil {
                finishComputerAudio(as: .denied)
            }
            if let me {
                roster[selfID] = RosterMember(session: me["session_id"] as? String, joinedAt: Self.number(me["joined_at"]))
                applySelfAcl(me)
            }
            for peer in peers { announce(peer) }
        case "peer.joined":
            if let peer = data["peer"] as? [String: Any] { announce(peer) }
            updateComputerSound()
        case "peer.left":
            if let id = data["actor_id"] as? String { personLeft(id, session: data["session_id"] as? String) }
        case "acl.updated":
            guard let id = data["actor_id"] as? String else { break }
            if id == selfID {
                applySelfAcl(data)
            } else {
                others.people[id]?.mayPoint = Self.mayPoint(data)
                if let link = links[id] { applySoundPermission(link) }
            }
        case "control.request":
            guard !isGuest, let id = data["actor_id"] as? String, roster[id] != nil, !refused.contains(id) else { break }
            if let link = links[id], [.disconnected, .failed, .closed].contains(link.pc.connectionState) { break }
            let name = names[id] ?? (data["display_name"] as? String) ?? "Your friend"
            let surface = data["surface_id"] as? String ?? target?.surfaceID ?? ""
            let peerKey = others.people[id]?.key
            onControlRequest?(target?.roomID ?? "", id, name, peerKey, surface)
        default:
            break
        }
    }

    /// Applies what this Mac may do now, whether learned live from `acl.updated` or from `room.snapshot` after a break.
    private func applySelfAcl(_ data: [String: Any]) {
        mayPoint = Self.mayPoint(data)
        let approval = data["control_approval"] as? [String: Any]
        setControlApproval(Self.hasActiveControlApproval(data), on: approval?["surface_id"] as? String)
        if !mayPoint, isGuest { setTalking(false); stopComputerAudio() }
    }

    /// One person's offer, answer or candidate, applied in the order it arrived for that person.
    private func handleWebRTC(_ event: RoomEvent, run: UUID) async {
        guard run == self.run, !Task.isCancelled,
              let id = event.data["from_actor"] as? String else { return }
        let session = event.data["from_session"] as? String
        guard isCurrentPeer(id, session: session) else { return }
        if event.name == "webrtc.offer" {
            await freshWays()
            // A stream break cannot invalidate a candidate already in the peer queue.
            // Leaving or replacing the peer cancels that queue and updates the roster.
            guard run == self.run, !Task.isCancelled, isCurrentPeer(id, session: session) else { return }
        }
        switch event.name {
        case "webrtc.offer": await handleOffer(event.data)
        case "webrtc.answer": await handleAnswer(event.data)
        case "webrtc.ice": await handleIce(event.data)
        default: break
        }
    }

    /// Removal events, applied the moment they arrive rather than in order with the queue.
    nonisolated static func isRemoval(_ name: String, _ data: [String: Any]) -> Bool {
        name == "room.revoked" || (name == "acl.updated" && (data["revoked"] as? Bool) == true)
    }

    /// Removed: the connection closes and the person is refused from now on, even after a new invite.
    private func removeNow(_ name: String, _ data: [String: Any], run: UUID) {
        guard run == self.run else { return }
        if name == "room.revoked" {
            end(run, because: Self.roomClosed)
            return
        }
        guard let id = data["actor_id"] as? String else { return }
        if id == selfID {
            end(run, because: Self.roomClosed)
            return
        }
        refused.insert(id)
        dropLink(id, removed: true)
    }

    /// Whether this actor is currently in the room with this exact session (absent != nil-session).
    private func isCurrentPeer(_ id: String, session: String?) -> Bool {
        guard id != selfID, !refused.contains(id), let member = roster[id] else { return false }
        return member.session == session
    }

    /// After an await: the share still runs, and this person was not removed and still has this connection.
    private func stillLinked(_ link: RoomViewerLink) -> Bool {
        run != nil && !refused.contains(link.remoteID) && links[link.remoteID] === link && link.pc.connectionState != .closed
    }

    /// After an await for signaling: still linked and this peer's session is still active in the roster.
    private func stillCurrent(_ link: RoomViewerLink) -> Bool {
        !Task.isCancelled && stillLinked(link) && isCurrentPeer(link.remoteID, session: link.session)
    }

    /// A person's display name in this room, from the room's list. Never taken from a message.
    public func displayName(of actorID: String) -> String? { names[actorID] }
    /// Somebody is here, on a connection that was checked.
    public var hasCompany: Bool { links.values.contains(where: \.checked) }

    private func cancelVisitCheck(_ id: String) {
        visitChecks.removeValue(forKey: id)?.task?.cancel()
    }

    private func confirmVisit(_ id: String, session: String, run: UUID) {
        guard let target, visitChecks[id]?.session != session else { return }
        cancelVisitCheck(id)
        let check = VisitCheck(session)
        visitChecks[id] = check
        let room = self.room, token = activeToken
        check.task = Task { @MainActor [weak self] in
            let reply = try? await room.call(origin: target.signalOrigin, method: "GET",
                                             path: Self.path(target, "snapshot"), token: token, body: nil)
            guard let self, self.run == run, self.visitChecks[id] === check else { return }
            defer { self.visitChecks[id] = nil }
            guard let snapshot = reply?["snapshot"] as? [String: Any],
                  let peers = snapshot["peers"] as? [[String: Any]] else { return }
            guard let peer = peers.first(where: { $0["actor_id"] as? String == id }) else {
                self.personLeft(id, session: self.roster[id]?.session)
                return
            }
            // The roster may already name a third visit.
            self.announce(peer, confirmed: true)
        }
    }

    private func announce(_ peer: [String: Any], confirmed: Bool = false) {
        guard let run, let id = peer["actor_id"] as? String, id != selfID, !refused.contains(id) else { return }
        let session = peer["session_id"] as? String
        let joinedAt = Self.number(peer["joined_at"])
        let previous = roster[id]
        let oldSession = previous?.session ?? links[id]?.session
        let oldJoinedAt = previous?.joinedAt ?? links[id]?.joinedAt
        if let oldSession, oldSession != session {
            guard let session else { return }
            if !confirmed, let time = oldJoinedAt, (joinedAt ?? time) <= time {
                confirmVisit(id, session: session, run: run)
                return
            }
        }
        // A fresh announcement may settle this check before the snapshot does.
        let held = visitChecks[id].flatMap { $0.session == session ? $0.held : nil } ?? []
        if confirmed || oldSession != session { cancelVisitCheck(id) }
        if let member = previous, member.session != session {
            replaceVisit(id)
        } else if let link = links[id], link.session != session {
            replaceVisit(id)
        }
        // Repeating a visit cannot move its start backwards.
        let time = oldSession == session ? oldJoinedAt ?? joinedAt : joinedAt
        roster[id] = RosterMember(session: session, joinedAt: time)
        if let link = links[id], link.session == session { link.joinedAt = time }
        if let name = peer["display_name"] as? String, !name.isEmpty { names[id] = name }
        others.people[id] = .init(name: names[id], mayPoint: peer["is_host"] as? Bool == true || Self.mayPoint(peer), key: others.people[id]?.key)
        for event in held { personQueues.submit(.signal(run, event), key: id) }
        if let link = links[id], link.session == session {
            applySoundPermission(link)
        }
        let opens = RoomPeerRules.opensPair(selfID: selfID, remoteID: id)
        switch RoomPeerRules.announce(opensPair: opens, current: links[id]?.snapshot, peerSession: session) {
        case .connect:
            connectWhenReady(id, session: session)
        case .restartIce:
            guard let link = links[id] else { break }
            link.offerTries = 0
            link.restartWatch?.cancel()
            link.restartWatch = Task { @MainActor [weak self, weak link] in
                guard let self, let link else { return }
                await self.restart(link)
            }
        case .offerAgain:
            if let link = links[id] { offerAgain(link) }
        case .nothing:
            break
        }
    }

    /// They are here again, or our own line is: the calls nobody could hear do not count.
    private func offerAgain(_ link: RoomViewerLink) {
        link.offerTries = 0
        armOfferWatch(link, ms: 300)
    }

    /// The connection for this person, session and connection id. The side that opens a pair picks the id;
    /// the other side takes it from the offer.
    @discardableResult
    private func linkFor(_ id: String, session: String?, connectionID: String?, opens: Bool) -> RoomViewerLink? {
        guard isRunning, isCurrentPeer(id, session: session) else { return nil }
        if let current = links[id], current.session == session, current.pc.connectionState != .closed,
           connectionID == nil || current.connectionID == connectionID {
            return current
        }
        if let old = links[id] {
            controlPeerLost(id)
            offers.close(old.connectionID)
        }
        let link = RoomViewerLink(
            remoteID: id, session: session, joinedAt: roster[id]?.joinedAt,
            connectionID: connectionID ?? RoomViewerLink.randomID(),
            initiator: opens, lines: dataChannels.prefix(2).map(\.label), owner: self
        )
        let config = RTCConfiguration()
        config.iceServers = iceServers
        config.iceTransportPolicy = iceTransportPolicy
        config.sdpSemantics = .unifiedPlan
        // When both call at the same moment, the polite side takes its own call back. Browsers always may, this library only when told.
        config.enableImplicitRollback = true
        guard let pc = factory.peerConnection(
            with: config,
            constraints: RTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil),
            delegate: link
        ) else { return nil }
        link.pc = pc
        link.pendingIce = earlyAddresses.take(from: id, session: session)
        links.replace(id, with: link)
        tellScreens()
        if opens {
            // The opening side creates the data channels and the video sender before its first offer.
            for spec in dataChannels {
                let cfg = RTCDataChannelConfiguration()
                cfg.isOrdered = spec.ordered
                cfg.maxRetransmits = spec.maxRetransmits
                if let channel = pc.dataChannel(forLabel: spec.label, configuration: cfg) {
                    attach(channel, to: link)
                }
            }
            ensureVideoSenders(link)
            // An empty lane for sound, and one for a picture if there is none. When both sides then add their own at the same moment,
            // one offer gives way to the other, which works only if this first offer settled how the lanes' parts are numbered.
            let empty = RTCRtpTransceiverInit()
            empty.direction = .recvOnly
            for kind in link.videoSenders.isEmpty ? [RTCRtpMediaType.audio, .video] : [.audio] { _ = pc.addTransceiver(of: kind, init: empty) }
        }
        return link
    }

    /// One video sender for each screen this Mac shares, for this person. No picture yet: nothing is sent until the
    /// answer is checked. True when one was added, which needs a new offer.
    @discardableResult
    private func ensureVideoSenders(_ link: RoomViewerLink) -> Bool {
        let isFirst = link.videoSenders.isEmpty
        var added = false
        for surfaceID in shares.keys.sorted() where link.videoSenders[surfaceID] == nil {
            let ini = RTCRtpTransceiverInit()
            ini.direction = .sendOnly
            ini.streamIds = [surfaceID]
            guard let transceiver = link.pc.addTransceiver(of: .video, init: ini) else { continue }
            try? transceiver.setCodecPreferences(Self.codecPreferences(factory), error: ())
            link.videoSenders[surfaceID] = transceiver.sender
            sizePicture(link, surfaceID)
            added = true
        }
        if added { link.needsNegotiation = true }
        if added, isFirst {
            // WebRTC tests a line only up to the most it is told here, and up to 5 Mbps when it is told nothing.
            link.pc.setBitrates(start: startBitrateBps.map(Double.init), most: maxBitrateBps.map(Double.init))
            link.line = maxBitrateBps.map { RoomLine(most: Double($0)) }
        }
        return added
    }

    /// In full, small or not at all, and made the way their program reads it, on this person's connection only.
    private func sizePicture(_ link: RoomViewerLink, _ surfaceID: String) {
        guard let sender = link.videoSenders[surfaceID], let share = shares[surfaceID] else { return }
        let parameters = sender.parameters, size = link.size(of: surfaceID)
        let way = RoomPictureWay(size, codecs: parameters.codecs.map(\.name), isThin: link.line?.isThin == true)
        for encoding in parameters.encodings {
            size.set(encoding, way, longestSide: Double(share.longestSide), maxFPS: Self.maxFPS, maxBitrateBps: maxBitrateBps)
        }
        // The shared encoder makes the best of a slow line itself.
        let degrade: RTCDegradationPreference = way == .own ? .maintainFramerate : .disabled
        parameters.degradationPreference = NSNumber(value: degrade.rawValue)
        sender.parameters = parameters
        // Not before both programs agreed on what is sent.
        let track = RoomPeerRules.pictureSender(verified: link.verified && !parameters.codecs.isEmpty, track: share.track(way))
        if sender.track?.trackId != track?.trackId { sender.track = track }
    }

    private func gate(_ link: RoomViewerLink) {
        for surfaceID in link.videoSenders.keys { sizePicture(link, surfaceID) }
    }

    private func negotiate(_ link: RoomViewerLink) async {
        guard stillCurrent(link), let target, !link.makingOffer, !link.answering, link.pc.connectionState != .closed else { return }
        // The run this offer belongs to, taken before the first await: a reply for an old share must not end a new one.
        let owned = run
        let attempt = UUID()
        var posted: String?
        link.creatingOffer = attempt
        link.needsNegotiation = false
        defer { if link.creatingOffer == attempt { link.creatingOffer = nil } }
        do {
            try await link.pc.setLocal()
            guard stillCurrent(link), link.creatingOffer == attempt,
                  let offer = link.pc.localDescription, offer.type == .offer else { return }
            let sig = try RoomSdpSigner.sdpSignature(
                RoomSdpMessage(roomID: target.roomID, fromActor: selfID, toActor: link.remoteID, direction: "offer",
                               kind: "p2p", connID: link.connectionID, offerSig: nil, sdp: offer.sdp),
                rootKey: target.e2eeKey
            )
            let proof = await proof(roomID: target.roomID, sdpSig: sig)
            guard stillCurrent(link), link.creatingOffer == attempt, link.pc.signalingState == .haveLocalOffer else { return }
            link.creatingOffer = nil
            link.offerSig = sig
            posted = sig
            _ = try await post(target, "offer", proof.merging([
                "to_actor": link.remoteID,
                "surface_id": target.surfaceID,
                "sdp": ["type": "offer", "sdp": offer.sdp],
                "sdp_sig": sig,
                "conn_id": link.connectionID,
                "conn_kind": "p2p",
                "offer_sig": NSNull(),
            ] as [String: Any]) { _, own in own })
            if stillCurrent(link), link.offerSig == sig { armOfferWatch(link, ms: 6000) }
        } catch is RoomVideoRoomGone {
            if let owned { end(owned, because: Self.roomClosed) }
        } catch {
            guard stillCurrent(link), link.creatingOffer == attempt || (posted != nil && link.offerSig == posted) else { return }
            if link.pc.signalingState != .haveLocalOffer { link.needsNegotiation = true }
            armOfferWatch(link, ms: 1500)
        }
    }

    /// What goes beside `sdp_sig` to say whose offer or answer it is.
    /// A guest signs with their key for this host (`guestKeys`), and leaves it out when the link does not say who the host is.
    private func proof(roomID: String, sdpSig: String) async -> [String: Any] {
        guard selfID == hostID || isGuest, let key = await personKey.value, let signature = try? key.signConnection(roomID: roomID, sdpSig: sdpSig) else { return [:] }
        return ["person_key": key.publicKey, "person_sig": signature]
    }

    /// Whoever answers as the host is not the person the link came from. They are not connected.
    public var onWrongHost: (@MainActor () -> Void)?

    private func isProved(_ message: [String: Any], from: String) -> Bool {
        let isHost = from == hostID && hostFingerprint != nil
        let isTrue = RoomPersonProof.isTrue(in: message, roomID: target?.roomID ?? "", mustBe: isHost ? hostFingerprint : nil)
        if isHost, !isTrue { onWrongHost?() }
        if isTrue { others.people[from]?.key = message["person_key"] as? String }
        return isTrue
    }

    /// No answer in time: offer again. A person who never answers is offered to a few times, then left alone.
    private func armOfferWatch(_ link: RoomViewerLink, ms: Int) {
        guard stillLinked(link), isCurrentPeer(link.remoteID, session: link.session), link.hasPendingOffer else { return }
        link.offerWatch?.cancel()
        link.offerWatch = Task { @MainActor [weak self, weak link] in
            try? await Task.sleep(for: .milliseconds(ms))
            guard !Task.isCancelled, let self, let link, self.stillCurrent(link) else { return }
            if RoomPeerRules.startsAfresh(opensPair: link.initiator, worked: link.verified, state: link.pc.connectionState, unanswered: link.pc.signalingState == .haveLocalOffer) {
                let (id, session) = (link.remoteID, link.session)
                self.retireTransport(id)
                self.connectWhenReady(id, session: session)
                return
            }
            link.offerTries += 1
            guard link.offerTries <= 10 else { return }
            if link.hasPendingOffer {
                await self.negotiate(link)
            }
        }
    }

    private func handleOffer(_ data: [String: Any]) async {
        guard let target, let from = data["from_actor"] as? String,
              let sdp = Self.sdpText(data["sdp"]) else { return }
        let fromSession = data["from_session"] as? String
        guard isCurrentPeer(from, session: fromSession) else { return }
        let connID = data["conn_id"] as? String ?? ""
        let kind = data["conn_kind"] as? String ?? ""
        let sig = data["sdp_sig"] as? String ?? ""
        do {
            // Checked before anything is applied.
            try RoomSdpSigner.verify(
                RoomSdpMessage(roomID: target.roomID, fromActor: from, toActor: selfID, direction: "offer",
                               kind: kind, connID: connID, offerSig: nil, sdp: sdp),
                sdpSig: sig, expectOfferSig: nil, selfActor: selfID, rootKey: target.e2eeKey
            )
        } catch {
            return
        }
        guard isProved(data, from: from) else { return }
        // Which connection this offer belongs to is settled before the ledger sees it. A working connection of the same session is kept.
        let choice = RoomPeerRules.connectionChoice(
            current: links[from].map { ($0.connectionID, $0.session, $0.pc.connectionState == .connected) },
            connectionID: connID, session: fromSession
        )
        if choice == .refuse { return }
        // Only a checked offer reaches the ledger. A repeat gets its answer again; a copy still being answered is ignored.
        let verdict: RoomOfferLedger.Verdict
        do {
            verdict = try offers.admit(connID, sig)
        } catch {
            return
        }
        if verdict == .resend {
            if isCurrentPeer(from, session: fromSession), let body = offers.answer(connID, sig) {
                _ = try? await post(target, "answer", body)
            }
            return
        }
        guard verdict == .process else { return }
        var answered = false
        defer { if !answered { offers.abandon(connID, sig) } }

        guard let link = linkFor(from, session: fromSession, connectionID: connID,
                                 opens: RoomPeerRules.opensPair(selfID: selfID, remoteID: from)) else { return }
        guard RoomPeerRules.offerAction(polite: !link.initiator, makingOffer: link.makingOffer,
                                        stable: link.pc.signalingState == .stable) == .apply else { return }
        link.checked = true
        // A crossing offer invalidates a proof that is still being made.
        if link.makingOffer || link.pc.signalingState == .haveLocalOffer { link.needsNegotiation = true }
        link.creatingOffer = nil
        link.offerSig = nil
        link.answering = true
        link.offerWatch?.cancel()
        do {
            defer { link.answering = false }
            try await link.pc.setRemote(RTCSessionDescription(type: .offer, sdp: sdp))
            guard stillLinked(link) else { return }
            await flushIce(link)
            guard stillLinked(link) else { return }
            try await link.pc.setLocal()
            guard stillLinked(link), let answer = link.pc.localDescription else { return }
            let sigOut = try RoomSdpSigner.sdpSignature(
                RoomSdpMessage(roomID: target.roomID, fromActor: selfID, toActor: from, direction: "answer",
                               kind: kind, connID: connID, offerSig: sig, sdp: answer.sdp),
                rootKey: target.e2eeKey
            )
            let answerBody = await proof(roomID: target.roomID, sdpSig: sigOut).merging([
                "to_actor": from,
                "sdp": ["type": "answer", "sdp": answer.sdp],
                "sdp_sig": sigOut,
                "conn_id": connID,
                "conn_kind": kind,
                "offer_sig": sig,
            ] as [String: Any]) { _, own in own }
            guard stillLinked(link) else { return }
            offers.finish(connID, sig, answer: answerBody)
            answered = true
            if stillCurrent(link) { _ = try? await post(target, "answer", answerBody) }
        } catch {
            return
        }
        guard stillLinked(link) else { return }
        // Our own video goes out in an offer of its own after this answer, as viewer.js does.
        // An offer of ours that gave way to theirs is gone with everything in it, so what it was for is offered again.
        ensureVideoSenders(link)
        gate(link)
        flushLanes(link)
        sendVoice(link)
        if hasUnsent(link) { link.needsNegotiation = true }
        await resumeNegotiation(link)
    }

    private func resumeNegotiation(_ link: RoomViewerLink) async {
        guard link.needsNegotiation, stillLinked(link), isCurrentPeer(link.remoteID, session: link.session) else { return }
        if Task.isCancelled { offerAgain(link) } else { await negotiate(link) }
    }

    /// Something of ours is not agreed on yet: a screen or our voice has no lane that sends, or no answer to us was checked.
    private func hasUnsent(_ link: RoomViewerLink) -> Bool {
        let ours = Set((Array(link.videoSenders.values) + [link.voiceSender].compactMap { $0 }).map(\.senderId))
        guard !ours.isEmpty else { return false }
        return !link.verified || link.pc.transceivers.contains { lane in
            var way = RTCRtpTransceiverDirection.inactive
            return ours.contains(lane.sender.senderId) && !(lane.currentDirection(&way) && [.sendOnly, .sendRecv].contains(way))
        }
    }

    private func handleAnswer(_ data: [String: Any]) async {
        guard let target, let from = data["from_actor"] as? String,
              let sdp = Self.sdpText(data["sdp"]), let link = links[from],
              isCurrentPeer(from, session: data["from_session"] as? String),
              link.session == (data["from_session"] as? String),
              data["conn_id"] as? String == link.connectionID,
              link.pc.signalingState == .haveLocalOffer else { return }
        let message = RoomSdpMessage(roomID: target.roomID, fromActor: from, toActor: selfID, direction: "answer",
                                     kind: data["conn_kind"] as? String ?? "", connID: link.connectionID,
                                     offerSig: data["offer_sig"] as? String, sdp: sdp)
        do {
            try RoomSdpSigner.verify(message, sdpSig: data["sdp_sig"] as? String, expectOfferSig: link.offerSig,
                                     selfActor: selfID, rootKey: target.e2eeKey)
            guard isProved(data, from: from) else { return }
            try await link.pc.setRemote(RTCSessionDescription(type: .answer, sdp: sdp))
        } catch {
            return
        }
        guard stillLinked(link) else { return }
        link.offerSig = nil
        link.offerTries = 0
        link.checked = true
        link.offerWatch?.cancel()
        await flushIce(link)
        guard stillLinked(link) else { return }
        link.verified = true
        ensureVideoSenders(link)
        gate(link)
        flushLanes(link)
        sendVoice(link)
        await resumeNegotiation(link)
    }

    private func handleIce(_ data: [String: Any]) async {
        guard let from = data["from_actor"] as? String,
              let entry = data["candidate"] as? [String: Any], let sdp = entry["candidate"] as? String else { return }
        let session = data["from_session"] as? String
        guard isCurrentPeer(from, session: session) else { return }
        let candidate = RTCIceCandidate(
            sdp: sdp,
            sdpMLineIndex: Int32((entry["sdpMLineIndex"] as? NSNumber)?.intValue ?? 0),
            sdpMid: entry["sdpMid"] as? String
        )
        guard let link = links[from], link.session == session else {
            earlyAddresses.hold(candidate, from: from, session: session)
            return
        }
        guard link.pc.remoteDescription != nil else {
            link.pendingIce.append(candidate)
            return
        }
        try? await link.pc.addIce(candidate)
    }

    private func flushIce(_ link: RoomViewerLink) async {
        while !link.pendingIce.isEmpty {
            let candidate = link.pendingIce.removeFirst()
            try? await link.pc.addIce(candidate)
        }
    }

    /// Transport failure does not revoke membership. A new connection proves its key again.
    private func replaceVisit(_ id: String) {
        earlyAddresses.forget(id)
        personQueues.cancel(id)
        retireTransport(id)
    }

    private func retireTransport(_ id: String) {
        controlPeerLost(id)
        guard let link = links[id] else { return }
        offers.close(link.connectionID)
        links.remove(id)
        others.people[id]?.key = nil
        updateComputerSound()
        tellScreens()
    }

    /// A person's connection ends: it closes, and the service is told who left (and whether they were removed).
    private func dropLink(_ id: String, removed: Bool) {
        if removed { cancelVisitCheck(id) }
        roster.removeValue(forKey: id)
        names[id] = nil
        others.people[id] = nil
        earlyAddresses.forget(id)
        personQueues.cancel(id)
        for other in links.values { other.cursor.remove(actor: id) }
        retireTransport(id)
        others.gone(id, removed: removed)
        if let target {
            frameSink(.personLeft(roomID: target.roomID, actorID: id, removed: removed))
        }
    }

    // MARK: Room messages (room-messages.md)

    private func attach(_ channel: RTCDataChannel, to link: RoomViewerLink) {
        if channel.label == ComputerAudioCapture.channel {
            link.stopHearingComputer()
            link.incomingSound = channel
            channel.delegate = link
            return
        }
        guard dataChannels.contains(where: { $0.label == channel.label }) else { return }
        channel.delegate = link
        link.dataChannels.append(channel)
        let lane = dataChannels.count > 1 && channel.label == dataChannels[1].label ? "control" : "cursor"
        link.lanes[lane] = channel
        if lane == "control" { link.queuedControl = drawn.map(\.text) + link.queuedControl }
        flushLanes(link)
    }

    /// The service's message for friends: to one person, or to everyone (toActor nil). The cursor lane keeps only
    /// the newest message per person and type (the service sends only cursors there); the control lane keeps every message, in order. Nothing goes to a person
    /// whose connection has not been checked.
    public func deliverRoomMessage(toActor: String?, fromActor: String?, lane: String, type: String = "", payload: String) {
        guard isRunning else { return }
        let recipients = RoomFrames.recipients(toActor: toActor, people: links.values.map { (id: $0.remoteID, checked: $0.checked) })
        for link in links.values where recipients.contains(link.remoteID) {
            switch lane {
            case "cursor":
                link.cursor.record(actor: fromActor ?? "", type: type, payload: payload, now: Self.now())
            case "control":
                link.queuedControl.append(payload)
            default:
                continue
            }
            flushLanes(link)
        }
    }

    /// What this person does on a friend's screen while watching it. Places are 0 to 1 across the picture, Y down.
    public enum Pointing: Sendable {
        case at(CGPoint, did: CursorDid? = nil)
        /// The pointer left the picture, last seen here.
        case left(CGPoint)
        case drew(id: String, [CGPoint])
        case tookBack(id: String)
    }

    /// The host let this person point and draw. False for somebody who may only watch, and until the room answers.
    public private(set) var mayPoint = false
    /// The host explicitly approved live screen control for this guest session (`BiometricGate` + unexpired approval).
    public var mayControl: Bool { approvedControlSurface != nil }
    public private(set) var approvedControlSurface: String?
    /// Fires whenever this guest's live control approval changes (approved, expired, or stopped by host).
    public var onControlApprovalChanged: (@MainActor (Bool) -> Void)?
    public private(set) var controlRequestReceipts: [String: ControlRequestReceipt] = [:]
    public var onControlRequestReceipt: (@MainActor (ControlRequestReceipt) -> Void)?
    private var controlRequestAttempts: [String: UUID] = [:]
    /// Host callback: a verified friend requested control of a shared surface.
    public var onControlRequest: (@MainActor (_ roomID: String, _ actorID: String, _ displayName: String, _ peerKey: String?, _ surfaceID: String) -> Void)?
    /// Host callback: a friend cancelled their pending control request.
    public var onControlCancel: (@MainActor (_ roomID: String, _ actorID: String) -> Void)?
    /// Host callback: a friend voluntarily handed back control.
    public var onControlHandback: (@MainActor (_ roomID: String, _ actorID: String) -> Void)?
    public var onControlPeerLost: (@MainActor (_ roomID: String, _ actorID: String) -> Void)?
    public var onControlSurfaceEnded: (@MainActor (_ roomID: String, _ surfaceID: String) -> Void)?
    public var onControlRoomInterrupted: (@MainActor (_ roomID: String) -> Void)?

    public func controlSurface(in roomID: String, surfaceID: String) -> HostControlDoor.Surface? {
        guard !isGuest, isRunning, target?.roomID == roomID else { return nil }
        return shares[surfaceID]?.controlSurface
    }

    private func controlSurfaceEnded(_ surfaceID: String) {
        if !isGuest, let roomID = target?.roomID { onControlSurfaceEnded?(roomID, surfaceID) }
    }

    private func controlPeerLost(_ id: String) {
        guard let target else { return }
        if isGuest {
            guard id == hostID else { return }
            setControlApproval(false)
            links[id]?.cursor.remove(actor: selfID)
            controlRequestAttempts.removeAll()
            for receipt in controlRequestReceipts.values where receipt.state.isPending {
                updateControlRequestReceipt(on: receipt.surfaceID, to: .failed, reason: "Disconnected from the host")
            }
        } else {
            onControlPeerLost?(target.roomID, id)
        }
    }

    /// This guest's own lines that are still there, sealed: whoever comes later gets them too.
    private var drawn: [(id: String, text: String)] = []
    /// Counts up for as long as this sender lives, so no sealed message reuses a number.
    private var sealedCount = 0

    private static func mayPoint(_ peer: [String: Any]?) -> Bool {
        ["draw", "control"].contains(peer?["acl_mode"] as? String)
    }

    private static func hasActiveControlApproval(_ data: [String: Any]?) -> Bool {
        guard (data?["acl_mode"] as? String) == "control",
              let approval = data?["control_approval"] as? [String: Any],
              (approval["revoked"] as? Bool) != true else {
            return false
        }
        if let expires = approval["expires_at"] as? Double {
            return expires > Date().timeIntervalSince1970 * 1000
        }
        return true
    }

    /// Guest asks the host for control of `surfaceID` (sealed over checked E2EE control lane + signal relay).
    public func requestControl(on surfaceID: String) {
        guard isRunning, isGuest, let target else {
            updateControlRequestReceipt(on: surfaceID, to: .failed, reason: "Not connected to the room")
            return
        }
        guard controlRequestReceipts[surfaceID]?.state.isPending != true else { return }
        let attempt = UUID()
        controlRequestAttempts[surfaceID] = attempt
        updateControlRequestReceipt(on: surfaceID, to: .sending)
        guard controlRequestAttempts[surfaceID] == attempt else { return }
        guard controlRequestReceipts[surfaceID]?.state == .sending else {
            controlRequestAttempts[surfaceID] = nil
            return
        }
        let sentViaPeer = hostID.flatMap { links[$0] }.map { sendControlRequest(on: surfaceID, over: $0) } ?? false
        let room = self.room, token = activeToken
        Task { [weak self] in
            guard self?.controlRequestAttempts[surfaceID] == attempt else { return }
            guard self?.controlRequestReceipts[surfaceID]?.state == .sending else {
                self?.controlRequestAttempts[surfaceID] = nil
                return
            }
            let sentViaRelay: Bool
            do {
                let reply = try await room.call(
                    origin: target.signalOrigin,
                    method: "POST",
                    path: Self.path(target, "control-request"),
                    token: token,
                    body: ["surface_id": surfaceID]
                )
                // A relay can accept the request without having a host event stream to reach.
                sentViaRelay = reply["ok"] as? Bool != false && (reply["delivered"] as? Int ?? 1) > 0
            } catch {
                sentViaRelay = false
            }
            guard let self, controlRequestAttempts[surfaceID] == attempt else { return }
            controlRequestAttempts[surfaceID] = nil
            switch controlRequestReceipts[surfaceID]?.state {
            case .sending:
                if sentViaPeer || sentViaRelay {
                    updateControlRequestReceipt(on: surfaceID, to: .delivered)
                } else {
                    updateControlRequestReceipt(on: surfaceID, to: .failed, reason: "Couldn't reach the host — try again")
                }
            case .cancelled where sentViaRelay:
                // The relay may have reached the host after the first cancellation.
                sendControlCancellation(on: surfaceID)
            default:
                break
            }
        }
    }

    /// Guest cancels a pending control request so a misclick never leaves anyone waiting.
    public func cancelControlRequest(on surfaceID: String) {
        updateControlRequestReceipt(on: surfaceID, to: .cancelled)
        sendControlCancellation(on: surfaceID)
    }

    private func sendControlCancellation(on surfaceID: String) {
        guard isRunning, isGuest, let hostID,
              let text = seal(["type": "control.cancel", "surface_id": surfaceID], on: surfaceID) else { return }
        deliverRoomMessage(toActor: hostID, fromActor: selfID, lane: "control", payload: text)
    }

    private func sendControlRequest(on surfaceID: String, over link: RoomViewerLink) -> Bool {
        guard link.checked, let channel = link.lanes["control"], channel.readyState == .open,
              let text = seal(["type": "control.request", "surface_id": surfaceID], on: surfaceID) else { return false }
        return channel.sendData(RTCDataBuffer(data: Data(text.utf8), isBinary: false))
    }

    private func updateControlRequestReceipt(on surfaceID: String, to state: ControlRequestReceiptState, reason: String? = nil) {
        let receipt = ControlRequestReceipt(surfaceID: surfaceID, state: state, reason: reason, updatedAt: Date())
        controlRequestReceipts[surfaceID] = receipt
        onControlRequestReceipt?(receipt)
    }

    private func setControlApproval(_ approved: Bool, on surfaceID: String? = nil) {
        let previous = approvedControlSurface
        if approved {
            // A snapshot or queued message from before a break cannot restore control.
            guard let surfaceID, previous == surfaceID || controlRequestReceipts[surfaceID]?.state.isPending == true else { return }
            approvedControlSurface = surfaceID
            if controlRequestReceipts[surfaceID]?.state != .idle {
                updateControlRequestReceipt(on: surfaceID, to: .idle)
            }
        } else if surfaceID == nil || surfaceID == previous {
            approvedControlSurface = nil
        }
        if previous != approvedControlSurface { onControlApprovalChanged?(mayControl) }
    }

    func receiveControlState(_ message: [String: Any], from actorID: String) {
        guard isRunning, isGuest, actorID == hostID, let approved = message["approved"] as? Bool else { return }
        let surfaceID = message["surface_id"] as? String
        setControlApproval(approved, on: surfaceID)
        guard !approved, let surfaceID else { return }
        let state = controlRequestReceipts[surfaceID]?.state
        guard state != .cancelled else { return }
        switch message["reason"] as? String {
        case "expired":
            updateControlRequestReceipt(on: surfaceID, to: .expired, reason: "Control request expired. Try again.")
        case "declined":
            updateControlRequestReceipt(on: surfaceID, to: .declined, reason: "The host declined your control request.")
        default:
            if state?.isPending == true {
                updateControlRequestReceipt(on: surfaceID, to: .declined, reason: "The host declined your control request.")
            }
        }
    }

    /// Guest hands back active control to the host.
    public func handBackControl(on surfaceID: String) {
        guard isRunning, isGuest else { return }
        if let text = seal(["type": "control.handback", "surface_id": surfaceID], on: surfaceID) {
            deliverRoomMessage(toActor: nil, fromActor: selfID, lane: "control", payload: text)
        }
    }

    /// Host notifies a checked guest immediately over E2EE when control is approved or stopped.
    public func notifyControlState(to actorID: String, approved: Bool, surfaceID: String, expiresAtMs: Double? = nil, reason: String? = nil) {
        guard isRunning, !isGuest else { return }
        var body: [String: Any] = [
            "type": "control.state",
            "approved": approved,
            "surface_id": surfaceID,
        ]
        if let expiresAtMs { body["expires_at"] = expiresAtMs }
        if let reason { body["reason"] = reason }
        tell(body, to: actorID, lane: "control")
    }

    /// Guest sends one normalized `(u, v)` or key/text control event over the checked E2EE control lane.
    /// Fails closed unless `mayControl == true`.
    @discardableResult
    public func sendControlInput(_ event: SurfaceInputEvent, on surfaceID: String) -> Bool {
        let lane = event.kind == .mouseMove ? "cursor" : "control"
        guard isRunning, isGuest, approvedControlSurface == surfaceID,
              let hostID, let link = links[hostID], link.checked,
              link.pc.connectionState == .connected, link.lanes[lane]?.readyState == .open else { return false }
        var payload: [String: Any] = [
            "kind": "control_\(event.kind.rawValue)",
            "actor_id": selfID,
            "surface_id": surfaceID,
        ]
        if let u = event.u { payload["u"] = Double(u) }
        if let v = event.v { payload["v"] = Double(v) }
        if let u2 = event.u2 { payload["u2"] = Double(u2) }
        if let v2 = event.v2 { payload["v2"] = Double(v2) }
        payload["button"] = event.button.rawValue
        if event.clicks > 1 { payload["clicks"] = event.clicks }
        if event.dx != 0 { payload["dx"] = event.dx }
        if event.dy != 0 { payload["dy"] = event.dy }
        if let key = event.key { payload["key"] = key }
        if let text = event.text { payload["text"] = text }
        if !event.modifiers.isEmpty { payload["modifiers"] = event.modifiers }
        guard let wire = seal(["type": "overlay.event", "event": payload], on: surfaceID) else { return false }
        deliverRoomMessage(toActor: hostID, fromActor: selfID, lane: lane, type: "control_input", payload: wire)
        return true
    }

    /// Shows everybody in the room what this person did on this screen, in the page's own shapes, sealed with the room's key.
    public func show(_ pointing: Pointing, on screen: RoomScreen) {
        guard isRunning, mayPoint else { return }
        var event: [String: Any] = ["actor_id": selfID, "surface_id": screen.surfaceID]
        var lane = "control"
        switch pointing {
        case .at(let place, _), .left(let place):
            lane = "cursor"
            event["kind"] = "cursor"
            event["u"] = place.x
            event["v"] = place.y
            if case .left = pointing { event["gone"] = true }
            if case .at(_, let did?) = pointing { event["did"] = did.wire }
        case .drew(let id, let points):
            event["kind"] = "stroke"
            event["item_id"] = id
            event["points"] = points.map { ["u": $0.x, "v": $0.y] }
        case .tookBack(let id):
            event["kind"] = "erase"
            event["item_id"] = id
        }
        guard let text = seal(["type": "overlay.event", "event": event], on: screen.surfaceID) else { return }
        switch pointing {
        case .drew(let id, _): drawn.append((id, text))
        case .tookBack(let id): drawn.removeAll { $0.id == id }
        case .at, .left: break
        }
        deliverRoomMessage(toActor: nil, fromActor: selfID, lane: lane, payload: text)
    }

    /// Locks a message with the room's key.
    private func seal(_ message: [String: Any], on surfaceID: String) -> String? {
        guard let target, let key = RoomFragmentLink.base64URLDecode(target.e2eeKey) else { return nil }
        sealedCount += 1
        // On the host's Mac the service seals too, under the same name, and counts from 1. No number may be used twice.
        let seq = isGuest ? sealedCount : 1 << 40 + sealedCount
        guard let plain = try? JSONSerialization.data(withJSONObject: message),
              let envelope = try? RoomDataSeal.seal(plain, keyData: key, roomID: target.roomID, surfaceID: surfaceID, actorID: selfID, seq: seq),
              let sealed = try? JSONSerialization.jsonObject(with: JSONEncoder().encode(envelope)),
              let wire = try? JSONSerialization.data(withJSONObject: ["encrypted": true, "envelope": sealed])
        else { return nil }
        return String(decoding: wire, as: UTF8.self)
    }

    // MARK: Moments from friends

    /// Somebody a moment can go to: their connection was checked. `id` is good in this room only, `key` lasts.
    public struct Friend: Equatable, Sendable {
        public let id: String
        public let name: String
        public let key: String?
        public let may: Bool
    }

    /// A message of the type `moment`, and whose checked connection brought it.
    public var onMoment: (@MainActor (_ room: String, _ from: String, _ message: [String: Any]) -> Void)?
    public var openRoomID: String? { isRunning ? target?.roomID : nil }
    /// Whoever only watches may send none.
    private var mayContribute: Bool { !isGuest || mayPoint }
    public var maySendMoments: Bool { mayContribute }
    public var friends: [Friend] {
        guard isRunning else { return [] }
        return others.people.compactMap { id, person in
            links[id]?.checked == true ? Friend(id: id, name: person.name ?? "", key: person.key, may: person.mayPoint) : nil
        }.sorted { ($0.name, $0.id) < ($1.name, $1.id) }
    }
    /// Somebody came, left, or may do something else now.
    public func onFriends(_ changed: @escaping @MainActor () -> Void) { others.peopleChanged = changed }

    /// To one person. `control` brings every message, in order. `cursor` is the fast lane: only the newest of this type counts,
    /// some never arrive, and nothing goes in parts there, so it is for small messages.
    public func tell(_ message: [String: Any], to id: String, lane: String = "control") {
        guard isRunning, let text = seal(message, on: "*") else { return }
        deliverRoomMessage(toActor: id, fromActor: selfID, lane: lane, type: message["type"] as? String ?? "", payload: text)
    }

    private func flushLanes(_ link: RoomViewerLink) {
        guard link.checked else { return }
        if let channel = link.lanes["control"], channel.readyState == .open {
            // Older apps treat unknown channels as cursors. Only open one after the peer opts in.
            if !link.advertisedSound, canExchangeSound(link), others.people[link.remoteID]?.mayPoint == true,
               let hello = seal(["type": ComputerAudioCapture.channel], on: "*") {
                link.advertisedSound = channel.sendData(RTCDataBuffer(data: Data(hello.utf8), isBinary: false))
            }
            while !link.queuedControl.isEmpty {
                for part in RoomParts.split(link.queuedControl.removeFirst(), id: UUID().uuidString) {
                    _ = channel.sendData(RTCDataBuffer(data: Data(part.utf8), isBinary: false))
                }
            }
            if isGuest, link.remoteID == hostID, link.pc.connectionState == .connected,
               link.lastControlRequestChannel !== channel {
                link.lastControlRequestChannel = channel
                if !mayControl {
                    for receipt in controlRequestReceipts.values where receipt.state == .delivered {
                        _ = sendControlRequest(on: receipt.surfaceID, over: link)
                    }
                }
            }
        } else {
            link.lastControlRequestChannel = nil
        }
        if let channel = link.lanes["cursor"], channel.readyState == .open, channel.bufferedAmount < Self.cursorBacklogBytes {
            for text in link.cursor.due(now: Self.now()) {
                _ = channel.sendData(RTCDataBuffer(data: Data(text.utf8), isBinary: false))
            }
        }
    }

    /// A friend's message, passed on as it arrived. The sender is the person this verified connection belongs to.
    private func received(_ link: RoomViewerLink, _ text: String) {
        // A long message comes in parts.
        guard stillLinked(link), link.checked, let target, case .whole(let text) = link.joiner.accept(text, at: Self.now() * 1000) else { return }
        let key = RoomFragmentLink.base64URLDecode(target.e2eeKey)
        let said = key.flatMap { RoomOthers.open(text, roomID: target.roomID, key: $0) }
        if said?["type"] as? String == ComputerAudioCapture.channel, stillLinked(link) {
            link.acceptsSound = true
            // The control message can overtake the close on the old data channel.
            link.closeOutgoingSound()
            openComputerAudio(link)
        } else if let said, said["type"] as? String == "moment" {
            if others.people[link.remoteID]?.mayPoint == true { onMoment?(target.roomID, link.remoteID, said) }
        } else if let said, said["type"] as? String == "control.request", !isGuest {
            guard isCurrentPeer(link.remoteID, session: link.session), link.pc.connectionState == .connected else { return }
            let name = names[link.remoteID] ?? "Your friend"
            let surface = said["surface_id"] as? String ?? target.surfaceID
            let peerKey = others.people[link.remoteID]?.key
            onControlRequest?(target.roomID, link.remoteID, name, peerKey, surface)
        } else if let said, said["type"] as? String == "control.cancel", !isGuest {
            onControlCancel?(target.roomID, link.remoteID)
        } else if let said, said["type"] as? String == "control.handback", !isGuest {
            onControlHandback?(target.roomID, link.remoteID)
        } else if let said, said["type"] as? String == "control.state", isGuest {
            guard link.pc.connectionState == .connected else { return }
            receiveControlState(said, from: link.remoteID)
        } else if let said, said["type"] as? String == "not_watching" {
            let before = link.shows
            link.shows = said
            for (surfaceID, share) in shares where RoomPictureSize.asked(in: before, for: surfaceID) ?? .full != link.size(of: surfaceID) {
                sizePicture(link, surfaceID)
                share.restartStill() // it comes back at once, also when nothing moves on it
            }
        } else if isGuest, let key {
            others.heard(text, from: link.remoteID, roomID: target.roomID, key: key)
        } else {
            frameSink(.messageIn(roomID: target.roomID, fromActor: link.remoteID, payload: text))
        }
    }

    /// This Mac is in somebody else's room.
    private var isGuest: Bool { target?.actorID.isEmpty == true }
    /// What the others point at and draw while this Mac is a guest. On the host's Mac the service does that.
    public private(set) lazy var others = RoomOthers()

    // MARK: Computer sound

    public enum ComputerSound: Equatable {
        case off, starting, waiting, sharing, denied, permissionDenied, failed, stopping, stopDelayed
        public var closing: Bool { self == .stopping || self == .stopDelayed }
        public var active: Bool { self == .starting || self == .waiting || self == .sharing }
    }
    public private(set) var computerSound: ComputerSound = .off {
        didSet { if oldValue != computerSound { onComputerSound?(computerSound) } }
    }
    public var onComputerSound: (@MainActor (ComputerSound) -> Void)?
    var makeComputerAudio: (ScreenKeepOutInputs) -> any ComputerAudioCapturing = { ComputerAudioCapture(excluding: $0) }
    var receiveComputerAudio: ((String, Data) -> Void)?
    private var source: (any ComputerAudioCapturing)?
    private var sendingSound: Task<Void, Never>?

    private var closingSource: (any ComputerAudioCapturing)?
    private var stopWarning: Task<Void, Never>?
    private var soundGeneration = 0

    public func startComputerAudio(excluding apps: ScreenKeepOutInputs = .init()) async {
        guard source == nil, closingSource == nil else { return }
        soundGeneration &+= 1
        guard ready, isRunning, membershipConfirmed, mayContribute else { computerSound = .denied; return }
        let capture = makeComputerAudio(apps)
        source = capture
        computerSound = .starting
        let (frames, input) = AsyncStream<Data>.makeStream(bufferingPolicy: .bufferingNewest(4))
        do {
            try await capture.start(samples: { input.yield($0) }, ended: { input.finish() })
        } catch {
            if source === capture {
                switch error as? MacCaptureError {
                case .permissionDenied: finishComputerAudio(as: .permissionDenied)
                case .consentRequired: finishComputerAudio(as: .denied)
                default: finishComputerAudio(as: .failed)
                }
            }
            return
        }
        guard source === capture else { return }
        guard !Task.isCancelled else { stopComputerAudio(); return }
        computerSound = .waiting
        for link in links.values { openComputerAudio(link) }
        sendingSound = Task { [weak self, weak capture] in
            for await frame in frames {
                guard let self, let capture, source === capture, !Task.isCancelled else { return }
                guard capture.hasConsent else { finishComputerAudio(as: .denied); return }
                guard membershipConfirmed, mayContribute else { continue }
                for link in links.values where canExchangeSound(link) {
                    guard let channel = link.outgoingSound, channel.readyState == .open,
                          channel.bufferedAmount < UInt64(frame.count * 4) else { continue }
                    _ = channel.sendData(RTCDataBuffer(data: frame, isBinary: true))
                }
            }
            if let self, let capture, source === capture {
                finishComputerAudio(as: capture.hasConsent ? .failed : .denied)
            }
        }
    }

    private func canExchangeSound(_ link: RoomViewerLink) -> Bool {
        membershipConfirmed && link.checked && stillLinked(link)
            && link.session != nil && isCurrentPeer(link.remoteID, session: link.session)
    }

    private func applySoundPermission(_ link: RoomViewerLink) {
        if !canExchangeSound(link) || others.people[link.remoteID]?.mayPoint != true {
            link.stopHearingComputer()
            link.advertisedSound = false
        } else if !link.advertisedSound {
            flushLanes(link)
        }
    }

    private func openComputerAudio(_ link: RoomViewerLink) {
        guard computerSound == .sharing || computerSound == .waiting, link.checked, link.acceptsSound, link.outgoingSound == nil,
              stillLinked(link) else { return }
        let audio = RTCDataChannelConfiguration()
        audio.isOrdered = true
        audio.maxRetransmits = 0
        link.outgoingSound = link.pc.dataChannel(forLabel: ComputerAudioCapture.channel, configuration: audio)
        link.outgoingSound?.delegate = link
        updateComputerSound()
    }

    private var applyingSnapshot = false
    private func updateComputerSound() {
        guard !applyingSnapshot else { return }
        guard computerSound == .sharing || computerSound == .waiting else { return }
        computerSound = mayContribute && links.values.contains { canExchangeSound($0) && $0.outgoingSound?.readyState == .open } ? .sharing : .waiting
    }

    public func stopComputerAudio() {
        finishComputerAudio(as: .off)
    }

    private var pendingStopResult: ComputerSound = .off
    private func finishComputerAudio(as result: ComputerSound) {
        pendingStopResult = result
        guard closingSource == nil else { return }
        sendingSound?.cancel()
        sendingSound = nil
        for link in links.values {
            link.closeOutgoingSound()
        }
        guard let old = source else { computerSound = result; return }
        source = nil
        closingSource = old
        let generation = soundGeneration
        computerSound = .stopping
        // A first call to macOS can hang without ever returning an error.
        stopWarning = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(1))
            guard !Task.isCancelled, let self, generation == soundGeneration, closingSource != nil else { return }
            computerSound = .stopDelayed
        }
        old.stop { [weak self] delayed in
            guard let self, generation == soundGeneration, closingSource != nil else { return }
            if delayed { computerSound = .stopDelayed; return }
            stopWarning?.cancel()
            stopWarning = nil
            closingSource = nil
            computerSound = pendingStopResult
        }
    }

    func hearComputer(_ link: RoomViewerLink, _ channel: RTCDataChannel, _ frame: Data) {
        guard canExchangeSound(link), link.incomingSound === channel,
              others.people[link.remoteID]?.mayPoint == true else { return }
        if let receiveComputerAudio { return receiveComputerAudio(link.remoteID, frame) }
        if link.playback == nil { link.playback = ComputerAudioPlayback() }
        link.playback?.play(frame)
    }

    // MARK: Voice

    /// This person's microphone goes to everybody they are connected to. The others' voices play by themselves.
    public private(set) var isTalking = false { didSet { if isTalking != oldValue { onTalking?(isTalking) } } }
    /// Also when the host takes it away.
    public var onTalking: (@MainActor (Bool) -> Void)?
    private var voice: RTCAudioTrack?

    /// Off means off: the microphone is let go, not sent as silence. Asks nothing: whoever calls this has the permission.
    public func setTalking(_ on: Bool) {
        guard isRunning, !on || mayPoint || !isGuest else { return }
        isTalking = on
        if on, voice == nil {
            let source = factory.audioSource(with: RTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil))
            voice = factory.audioTrack(with: source, trackId: "xdive-voice")
        }
        for link in links.values { sendVoice(link) }
    }

    /// Only on a connection whose offer or answer was checked. The first time it needs an offer of its own.
    private func sendVoice(_ link: RoomViewerLink) {
        if let sender = link.voiceSender {
            sender.track = isTalking ? voice : nil
        } else if isTalking, link.checked, let voice {
            link.voiceSender = link.pc.add(voice, streamIds: ["voice"])
            link.needsNegotiation = true
        }
    }

    // MARK: Screens of the others

    /// The screens the others share with this Mac now. Told again on each change.
    public var onScreens: (@MainActor ([RoomScreen]) -> Void)?
    private var toldScreens: [String] = []

    private func tellScreens() {
        let screens = links.values.flatMap { link in
            link.screens.map { RoomScreen(from: link.remoteID, name: names[link.remoteID], surfaceID: $0.key, size: $0.value.size, track: $0.value.track) }
        }.sorted { $0.id < $1.id }
        let now = screens.map { "\($0.id) \($0.track.trackId) \($0.size ?? .zero)" }
        guard now != toldScreens else { return }
        toldScreens = now
        if isGuest { others.screens(screens) }
        onScreens?(screens)
    }

    // MARK: Callbacks from WebRTC (already on the main actor)

    func linkScreen(_ link: RoomViewerLink, _ surfaceID: String, _ track: RTCVideoTrack) {
        guard isRunning, links[link.remoteID] === link else { return }
        let shape = RoomScreenShape { [weak self, weak link] size in
            Task { @MainActor in
                guard let self, let link, link.screens[surfaceID]?.track === track else { return }
                link.screens[surfaceID]?.size = size
                self.tellScreens()
            }
        }
        link.screens[surfaceID] = (track, shape, nil)
        track.add(shape)
        tellScreens()
    }

    func linkScreenGone(_ link: RoomViewerLink, _ trackID: String) {
        guard links[link.remoteID] === link else { return }
        link.screens = link.screens.filter { $0.value.track.trackId != trackID }
        tellScreens()
    }

    func linkNeedsOffer(_ link: RoomViewerLink) {
        guard isRunning, links[link.remoteID] === link else { return }
        if !link.makingOffer { link.needsNegotiation = true }
        guard !link.answering, !link.makingOffer, stillCurrent(link), link.pc.signalingState == .stable else { return }
        Task { @MainActor in
            if link.needsNegotiation, link.pc.signalingState == .stable { await self.negotiate(link) }
        }
    }

    func linkFoundCandidate(_ link: RoomViewerLink, _ candidate: RTCIceCandidate) {
        guard let target, stillCurrent(link) else { return }
        let body: [String: Any] = [
            "to_actor": link.remoteID,
            "candidate": [
                "candidate": candidate.sdp,
                "sdpMid": candidate.sdpMid ?? "",
                "sdpMLineIndex": Int(candidate.sdpMLineIndex),
            ],
        ]
        Task { @MainActor in
            guard self.stillCurrent(link) else { return }
            _ = try? await self.post(target, "ice", body)
        }
    }

    func linkOpenedChannel(_ link: RoomViewerLink, _ channel: RTCDataChannel) {
        guard isRunning, links[link.remoteID] === link else { return }
        attach(channel, to: link)
    }

    func channelStateChanged(_ link: RoomViewerLink, channel: RTCDataChannel) {
        guard links[link.remoteID] === link else { return }
        if link.lanes["control"] === channel, channel.readyState == .closed { controlPeerLost(link.remoteID) }
        updateComputerSound()
        flushLanes(link)
    }

    func channelReceived(_ link: RoomViewerLink, _ text: String) {
        received(link, text)
    }

    func linkStateChanged(_ link: RoomViewerLink, _ state: RTCPeerConnectionState) {
        guard isRunning, links[link.remoteID] === link else { return }
        if state == .disconnected || state == .failed || state == .closed {
            guard isCurrentPeer(link.remoteID, session: link.session) else {
                dropLink(link.remoteID, removed: false)
                return
            }
            controlPeerLost(link.remoteID)
        }
        switch state {
        case .connected:
            link.offerTries = 0
            link.disconnectWatch?.cancel()
            link.failWatch?.cancel()
            shares.values.forEach { $0.restartStill() }
        case .disconnected:
            link.lastControlRequestChannel = nil
            link.disconnectWatch?.cancel()
            link.disconnectWatch = Task { @MainActor [weak self, weak link] in
                try? await Task.sleep(for: .seconds(3))
                guard !Task.isCancelled, let self, let link, self.stillCurrent(link), link.pc.connectionState == .disconnected else { return }
                await self.restart(link)
            }
        case .failed:
            link.lastControlRequestChannel = nil
            // A failed transport can be replaced. Only a room event can end the visit.
            link.failWatch?.cancel()
            link.failWatch = Task { @MainActor [weak self, weak link] in
                if let self, let link { await self.restart(link) }
                try? await Task.sleep(for: .seconds(RoomPeerRules.failureGrace))
                guard !Task.isCancelled, let self, let link, self.stillCurrent(link), link.pc.connectionState == .failed else { return }
                self.failedTransport(link)
            }
        default:
            break
        }
    }

    func failedTransport(_ link: RoomViewerLink) {
        guard stillLinked(link) else { return }
        let id = link.remoteID
        let session = link.session
        retireTransport(id)
        if isCurrentPeer(id, session: session), RoomPeerRules.reconnectsAfterFailure(opensPair: link.initiator) {
            connectWhenReady(id, session: session, after: .seconds(1))
        }
    }

    /// Someone closed the room. If the two of us are still connected, only their line to the server is gone: the
    /// picture goes on until our own connection ends too. Without this, the Mac goes on calling people who left.
    func personLeft(_ id: String, session: String?) {
        if let check = visitChecks[id], check.session == session { cancelVisitCheck(id) }
        guard isCurrentPeer(id, session: session) else { return }
        roster.removeValue(forKey: id)
        earlyAddresses.forget(id)
        personQueues.cancel(id, keepingOrder: links[id]?.pc.connectionState == .connected)
        guard let link = links[id] else {
            if others.people[id] != nil { dropLink(id, removed: false) } else { controlPeerLost(id) }
            return
        }
        guard link.session == session else { return }
        if link.pc.connectionState == .connected {
            controlPeerLost(id)
            link.cancelWatches()
            link.pendingIce.removeAll()
            applySoundPermission(link)
            updateComputerSound()
        } else {
            dropLink(id, removed: false)
        }
    }

    private func connectWhenReady(_ id: String, session: String?, after delay: Duration = .zero) {
        guard let run else { return }
        personQueues.submit(.connect(run, id, session, delay), key: id)
    }

    /// The opening side starts a new connection to someone who is still in the room (as announce does).
    private func reconnect(_ id: String, session: String?) {
        guard isRunning, links[id] == nil, isCurrentPeer(id, session: session) else { return }
        linkFor(id, session: session, connectionID: nil, opens: true)
    }

    /// The owner invited this person again from this app: they may connect again. Room messages never do this.
    public func allowAgain(_ actorID: String) {
        refused.remove(actorID)
    }

    // MARK: Ending

    private func end(_ run: UUID, because why: String) {
        guard run == self.run else { return }
        let report = onStopped
        stop()
        report?(why)
    }

    private func post(_ target: Target, _ route: String, _ body: [String: Any]) async throws -> [String: Any] {
        try await room.call(origin: target.signalOrigin, method: "POST", path: Self.path(target, route),
                            token: activeToken, body: body)
    }

    // MARK: Helpers

    static func path(_ target: Target, _ route: String) -> String {
        let id = target.roomID.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? target.roomID
        return "rooms/\(id)/\(route)"
    }

    static func number(_ value: Any?) -> Double? {
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
        return number.doubleValue
    }

    static func sdpText(_ value: Any?) -> String? {
        (value as? [String: Any])?["sdp"] as? String
    }

    static func now() -> TimeInterval {
        ProcessInfo.processInfo.systemUptime
    }

    static func screen(displayID: CGDirectDisplayID) -> NSScreen? {
        NSScreen.screens.first { screen in
            (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value == displayID
        }
    }

    /// The scale of the display a point is on. The point and the display frames are in the window server's space.
    static func backingScale(x: CGFloat, y: CGFloat) -> Double {
        let ids = NSScreen.screens.compactMap { screen in
            (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber).map { CGDirectDisplayID($0.uint32Value) }
        }
        guard let index = RoomDisplayLayout.displayIndex(containing: CGPoint(x: x, y: y), in: ids.map { CGDisplayBounds($0) }) else {
            return 2
        }
        return Double(screen(displayID: ids[index])?.backingScaleFactor ?? 2)
    }

    static func displayID(scopeID: String, scopeTarget: String?) -> CGDirectDisplayID? {
        guard scopeID == "display" else { return scopeID == "entire_screen" ? CGMainDisplayID() : nil }
        let screen = NSScreen.screens.first { screen in
            scopeTarget.map { screen.localizedName.localizedCaseInsensitiveCompare($0) == .orderedSame } ?? false
        }
        let number = screen?.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber
        return number.map { CGDirectDisplayID($0.uint32Value) }
    }

    /// What the video chip makes first, then VP9 and VP8: the other program answers with the first one it can play. RTX is no
    /// picture: with it a lost part is sent again, and the line is tested.
    static func codecPreferences(_ factory: RTCPeerConnectionFactory) -> [RTCRtpCodecCapability] {
        let all = factory.rtpSenderCapabilities(forKind: "video").codecs
        return ["H265", "H264", "VP9", "VP8", "RTX"].flatMap { name in all.filter { $0.name.uppercased() == name } }
    }

    static func iceServer(_ entry: [String: Any]) -> RTCIceServer {
        let urls = entry["urls"] as? [String] ?? (entry["urls"] as? String).map { [$0] } ?? []
        return RTCIceServer(urlStrings: urls, username: entry["username"] as? String, credential: entry["credential"] as? String)
    }

    static func parseDataChannels(_ transport: [String: Any]?) -> [RoomDataChannel] {
        let cursors = transport?["cursors"] as? [String: Any]
        let control = transport?["control"] as? [String: Any]
        return [
            RoomDataChannel(label: cursors?["label"] as? String ?? "xdive-cursors",
                            ordered: cursors?["ordered"] as? Bool ?? false,
                            maxRetransmits: Int32(cursors?["maxRetransmits"] as? Int ?? 0)),
            RoomDataChannel(label: control?["label"] as? String ?? "xdive-control",
                            ordered: control?["ordered"] as? Bool ?? true,
                            maxRetransmits: -1),
        ]
    }
}

/// One screen somebody in the room shares with this Mac.
public struct RoomScreen: Identifiable {
    public let from: String
    /// Their display name, from the room's list.
    public let name: String?
    /// What the sender calls it. The Mac app sends the surface's id; a browser sends an id of its own.
    public let surfaceID: String
    /// The shape of its pictures. nil until the first one is here.
    public let size: CGSize?
    public let track: RTCVideoTrack
    public var id: String { "\(from)/\(surfaceID)" }

    public init(from: String, name: String?, surfaceID: String, size: CGSize?, track: RTCVideoTrack) {
        (self.from, self.name, self.surfaceID, self.size, self.track) = (from, name, surfaceID, size, track)
    }
}

// MARK: - One connection

extension RoomLinkState {
    init(_ state: RTCPeerConnectionState) {
        switch state {
        case .new: self = .new
        case .connecting: self = .connecting
        case .connected: self = .connected
        case .disconnected: self = .disconnected
        case .failed: self = .failed
        case .closed: self = .closed
        @unknown default: self = .new
        }
    }
}

/// One connection to one person. WebRTC calls its delegates on its own threads; each call is handed to the
/// sender on the main actor, where all the state is read and written.
final class RoomViewerLink: NSObject, RTCPeerConnectionDelegate, RTCDataChannelDelegate, RoomLinkClosing, @unchecked Sendable {
    let remoteID: String
    let session: String?
    var joinedAt: Double?
    let initiator: Bool
    let connectionID: String
    /// The lines this version knows. One it doesn't know is left alone: a newer friend may bring it.
    private let lines: [String]
    private let openedAt = Date()
    weak var owner: RoomVideoSender?
    var pc: RTCPeerConnection!
    var creatingOffer: UUID?
    var makingOffer: Bool { creatingOffer != nil }
    var answering = false
    /// The answer to our offer was checked: the picture may be sent.
    var verified = false
    /// Some offer or answer from this person was checked: messages may pass both ways.
    var checked = false
    var offerSig: String?
    var offerTries = 0
    var pendingIce: [RTCIceCandidate] = []
    /// Local track or channel changes not yet reflected in a local offer.
    var needsNegotiation = false
    var hasPendingOffer: Bool { pc.signalingState == .haveLocalOffer || needsNegotiation }
    /// What goes to them, by surface id, and what they last said they show of it.
    var videoSenders: [String: RTCRtpSender] = [:]
    var shows: [String: Any] = [:]
    func size(of surfaceID: String) -> RoomPictureSize { RoomPictureSize.asked(in: shows, for: surfaceID) ?? .full }
    /// What their line carried lately, and whether it is asked about right now.
    var line: RoomLine?, isAsked = false
    var advertisedSound = false, acceptsSound = false
    var outgoingSound: RTCDataChannel?, incomingSound: RTCDataChannel?
    // Bound work *before* the hop to the main queue as well as in the audio engine.
    private let soundSlots = DispatchSemaphore(value: 6)
    var playback: ComputerAudioPlayback?
    func closeOutgoingSound() {
        outgoingSound?.delegate = nil
        outgoingSound?.close()
        outgoingSound = nil
    }
    func stopHearingComputer() {
        incomingSound?.delegate = nil
        incomingSound?.close()
        incomingSound = nil
        playback?.stop()
        playback = nil
    }
    var voiceSender: RTCRtpSender?
    let joiner = RoomPartsJoiner()
    /// What this person shares with us, by surface id.
    var screens: [String: (track: RTCVideoTrack, shape: RoomScreenShape, size: CGSize?)] = [:]
    var dataChannels: [RTCDataChannel] = []
    /// The open channels by lane: "cursor" and "control".
    var lanes: [String: RTCDataChannel] = [:]
    /// The newest message per person and type on the fast lane of this connection (see RoomCursorLane).
    var cursor = RoomCursorLane()
    var queuedControl: [String] = []
    weak var lastControlRequestChannel: RTCDataChannel?
    var offerWatch: Task<Void, Never>?
    var restartWatch: Task<Void, Never>?
    var disconnectWatch: Task<Void, Never>?
    /// The restart and wait after a failed connection (see linkStateChanged).
    var failWatch: Task<Void, Never>?

    init(remoteID: String, session: String?, joinedAt: Double? = nil, connectionID: String, initiator: Bool, lines: [String], owner: RoomVideoSender?) {
        self.remoteID = remoteID
        self.session = session
        self.joinedAt = joinedAt
        self.connectionID = connectionID
        self.initiator = initiator
        self.lines = lines
        self.owner = owner
        super.init()
    }

    var snapshot: RoomLinkSnapshot {
        RoomLinkSnapshot(
            session: session,
            state: RoomLinkState(pc.connectionState),
            haveLocalOffer: hasPendingOffer,
            isOld: Date().timeIntervalSince(openedAt) > 5
        )
    }

    func cancelWatches() {
        offerWatch?.cancel()
        offerWatch = nil
        restartWatch?.cancel()
        restartWatch = nil
        disconnectWatch?.cancel()
        disconnectWatch = nil
        failWatch?.cancel()
        failWatch = nil
    }

    func closeLink() {
        cancelWatches()
        stopHearingComputer()
        closeOutgoingSound()
        for channel in dataChannels {
            channel.delegate = nil
            channel.close()
        }
        dataChannels = []
        lanes = [:]
        videoSenders = [:]
        screens = [:]
        pc?.close()
    }

    /// A random id for one connection. Both ends of the connection use it, so it is written in every offer and answer.
    static func randomID() -> String {
        var bytes = [UInt8](repeating: 0, count: 16)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        return RoomFragmentLink.base64URLEncode(Data(bytes))
    }

    func peerConnectionShouldNegotiate(_ peerConnection: RTCPeerConnection) {
        Task { @MainActor in owner?.linkNeedsOffer(self) }
    }

    func peerConnection(_ peerConnection: RTCPeerConnection, didGenerate candidate: RTCIceCandidate) {
        Task { @MainActor in owner?.linkFoundCandidate(self, candidate) }
    }

    func peerConnection(_ peerConnection: RTCPeerConnection, didChange newState: RTCPeerConnectionState) {
        Task { @MainActor in owner?.linkStateChanged(self, newState) }
    }

    func peerConnection(_ peerConnection: RTCPeerConnection, didAdd rtpReceiver: RTCRtpReceiver, streams mediaStreams: [RTCMediaStream]) {
        guard let track = rtpReceiver.track as? RTCVideoTrack, let surfaceID = mediaStreams.first?.streamId else { return }
        Task { @MainActor in owner?.linkScreen(self, surfaceID, track) }
    }

    func peerConnection(_ peerConnection: RTCPeerConnection, didRemove rtpReceiver: RTCRtpReceiver) {
        guard let id = rtpReceiver.track?.trackId else { return }
        Task { @MainActor in owner?.linkScreenGone(self, id) }
    }

    func peerConnection(_ peerConnection: RTCPeerConnection, didOpen dataChannel: RTCDataChannel) {
        // The first message comes at once, and what comes while nobody listens is lost.
        if lines.contains(dataChannel.label) { dataChannel.delegate = self }
        Task { @MainActor in owner?.linkOpenedChannel(self, dataChannel) }
    }

    func dataChannelDidChangeState(_ dataChannel: RTCDataChannel) {
        Task { @MainActor in
            if dataChannel.readyState == .closed {
                if incomingSound === dataChannel { stopHearingComputer(); return }
                if outgoingSound === dataChannel {
                    dataChannel.delegate = nil
                    outgoingSound = nil
                } else if dataChannel.label == ComputerAudioCapture.channel { return }
            }
            owner?.channelStateChanged(self, channel: dataChannel)
        }
    }

    func dataChannel(_ dataChannel: RTCDataChannel, didReceiveMessageWith buffer: RTCDataBuffer) {
        if dataChannel.label == ComputerAudioCapture.channel {
            guard buffer.isBinary, buffer.data.count == ComputerAudioCapture.format.bytesPerChunk else { return }
            guard soundSlots.wait(timeout: .now()) == .success else { return }
            let frame = buffer.data
            DispatchQueue.main.async {
                defer { self.soundSlots.signal() }
                MainActor.assumeIsolated { self.owner?.hearComputer(self, dataChannel, frame) }
            }
            return
        }
        guard !buffer.isBinary, let text = String(data: buffer.data, encoding: .utf8) else { return }
        // The main queue runs in order, so one friend's messages (cursors included) keep the order they arrived in.
        DispatchQueue.main.async { MainActor.assumeIsolated { self.owner?.channelReceived(self, text) } }
    }

    func peerConnection(_ peerConnection: RTCPeerConnection, didChange stateChanged: RTCSignalingState) {}
    func peerConnection(_ peerConnection: RTCPeerConnection, didAdd stream: RTCMediaStream) {}
    func peerConnection(_ peerConnection: RTCPeerConnection, didRemove stream: RTCMediaStream) {}
    func peerConnection(_ peerConnection: RTCPeerConnection, didChange newState: RTCIceConnectionState) {}
    func peerConnection(_ peerConnection: RTCPeerConnection, didChange newState: RTCIceGatheringState) {}
    func peerConnection(_ peerConnection: RTCPeerConnection, didRemove candidates: [RTCIceCandidate]) {}
}

// MARK: - WebRTC promise wrappers

private extension RTCPeerConnection {
    func setRemote(_ description: RTCSessionDescription) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            setRemoteDescription(description) { error in
                if let error { continuation.resume(throwing: error) } else { continuation.resume() }
            }
        }
    }

    /// The implicit offer or answer: WebRTC makes it from the current state.
    func setLocal() async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            setLocalDescriptionWithCompletionHandler({ error in
                if let error { continuation.resume(throwing: error) } else { continuation.resume() }
            })
        }
    }

    func addIce(_ candidate: RTCIceCandidate) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            add(candidate) { error in
                if let error { continuation.resume(throwing: error) } else { continuation.resume() }
            }
        }
    }
}
