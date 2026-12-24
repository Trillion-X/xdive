// Live video from the Mac app to each person in a room (R1). One WebRTC connection per person, sent
// straight to them. The rules follow show/viewer.js: the lower actor id opens each pair, every offer and
// answer is checked before it is applied, and a picture goes only on a connection whose answer was checked.
// Cursors and drawings ride the same connections (room-messages.md); the daemon seals and opens them.

import AppKit
import CoreGraphics
import CoreVideo
import CryptoKit
import Foundation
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
        var closed = false
    }

    private var entries: [String: Entry] = [:]

    mutating func admit(_ connID: String, _ sig: String) throws -> Verdict {
        var entry = entries[connID] ?? Entry()
        defer { entries[connID] = entry }
        if entry.closed { throw Failure.connectionEnded }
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
        var entry = entries[connID] ?? Entry()
        entry.closed = true
        entry.earlier = []
        entry.answer = nil
        entries[connID] = entry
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
}

/// Which window a window share is of. The owner's choice is a window id; a name is never used to pick one.
public enum RoomWindowChoice {
    /// The windows the owner can pick: everything except xDive's own windows.
    public static func isShareable(_ window: ActorSurfaceWindowCandidate, ownBundleID: String?) -> Bool {
        if let ownBundleID, window.bundleIdentifier == ownBundleID { return false }
        return true
    }

    /// The saved choice once the list is read again. Only a window share has window choices: any other scope keeps its
    /// choice, and a window choice is cleared when its window is no longer in the list.
    public static func choiceAfterRefresh(scopeID: String, chosen: String, windows: [ActorSurfaceWindowCandidate]) -> String {
        guard scopeID == "window", !chosen.isEmpty else { return chosen }
        return windows.contains(where: { String($0.windowID) == chosen }) ? chosen : ""
    }

    /// The picked window, or nil when it is gone or is xDive's own. Never another window.
    static func pick(_ chosen: String, in windows: [ActorSurfaceWindowCandidate], excludingBundleID own: String?) -> ActorSurfaceWindowCandidate? {
        guard let id = CGWindowID(chosen), let window = windows.first(where: { $0.windowID == id }) else { return nil }
        if let own, window.bundleIdentifier == own { return nil }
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
            if current.state == .failed || current.state == .disconnected { return .restartIce }
            return opensPair && current.haveLocalOffer ? .offerAgain : .nothing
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
        request.timeoutInterval = 120
        request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        let (bytes, response) = try await URLSession.shared.bytes(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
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

/// The daemon side of the room: the app hands it what friends sent and what it saw, and the daemon's
/// answers go back through the same call. Names are in protocol/xdive-protocol.v1.json.
public typealias RoomDaemonSink = @Sendable ([String: Any]) async -> Void

/// A person's webrtc event, with the share it arrived in.
struct RoomPersonWork: @unchecked Sendable {
    let run: UUID
    let event: RoomEvent
}

struct RoomEvent: @unchecked Sendable {
    let name: String
    let data: [String: Any]
}

struct RoomDataChannel {
    let label: String
    let ordered: Bool
    let maxRetransmits: Int32
}

// MARK: - Sender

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
        /// The surface as it was published to the daemon. Its bounds are re-sent when the window or display moves.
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
    /// The longer side of the picture, in pixels, at most. Shown at the real size up to this.
    public static let maxEdgePx = 2560
    /// Pictures a second. The screen is captured no faster than this.
    public static let maxFPS = 60
    /// The room's video setting, `max_bitrate_bps` in surface-policies.json (6 Mbps). Used when the row lacks it.
    public static let rowMaxBitrateBps = 6_000_000
    /// A cursor waits while more than this is still queued on its channel; the newest one then replaces it.
    private static let cursorBacklogBytes: UInt64 = 65_536

    private static let sslReady: Bool = RTCInitializeSSL()

    public private(set) var isRunning = false
    /// Where room messages and surface updates go. The view sets it to the daemon's call.
    public var daemon: RoomDaemonSink = { _ in }
    /// Room frames (room.message.in, room.person.left) go to the owner's web socket through this, not the control socket.
    public var frameSink: @Sendable (RoomFrame) -> Void = { _ in }
    /// The most bits per second each person's video may take; a slow connection goes below it by itself.
    /// nil leaves WebRTC's own 2.5 Mbps, which drops a third of the pictures at 1080p. Only measurements use nil.
    public var maxBitrateBps: Int? = rowMaxBitrateBps
    /// What a new connection is taken to manage before WebRTC has measured it. nil: WebRTC's own low start, from which it climbs.
    public var startBitrateBps: Int?

    /// Where the shared window or display is now, in the points all screens share: at once if known, then on each change.
    public var onSurfaceMoved: (@MainActor (CGRect) -> Void)? {
        didSet { if let lastBounds { onSurfaceMoved?(lastBounds.frame) } }
    }

    private let captureBackend: any ActorSurfaceBufferCaptureBackend
    private let room: any RoomVideoRoomTransport
    private let factory: RTCPeerConnectionFactory
    /// Proves that this Mac is the host its links name. Read off the main thread, once.
    private var personKey: Task<RoomPersonKey?, Never>
    private let guestKeys: URL?

    private var run: UUID?
    private var target: Target?
    private var onStopped: (@Sendable (String) -> Void)?
    private var selfID = ""
    /// The host, and the key they must prove to hold: only when this Mac joined from a link that names it.
    private var hostID: String?
    private var hostFingerprint: String?
    private var joinStarted = false
    private var ready = false
    private var pendingEvents: [RoomEvent] = []
    /// One ordered queue per person for their offers, answers and candidates (see receive).
    private lazy var personQueues = RoomKeyedQueues<RoomPersonWork> { [weak self] work in
        await self?.handleWebRTC(work.event, run: work.run)
    }
    private var eventContinuation: AsyncStream<RoomEvent>.Continuation?
    private var eventsTask: Task<Void, Never>?
    private var roomTask: Task<Void, Never>?
    /// The wait before the event stream is opened again. Reset to 0.25 s each time a stream opens.
    private var reconnectWait: Double = 0.25
    private var keepaliveTask: Task<Void, Never>?
    private var links = RoomLinkTable<RoomViewerLink>()
    /// Display names from the room's list, by actor id. Dropped when the person leaves or is removed.
    private var names: [String: String] = [:]
    /// The keep-out choice in force for this share, and the watch that looks again when apps change.
    private var keepOutNow = ScreenKeepOutInputs()
    private var keepOutWatch: [NSObjectProtocol] = []
    private var keepOutTimer: Task<Void, Never>?
    /// People removed from this share. Cleared only by allowAgain, never by a room message.
    var refused: Set<String> = []
    private var offers = RoomOfferLedger()
    private var earlyAddresses = RoomEarlyAddresses<RTCIceCandidate>()
    private var iceServers: [RTCIceServer] = []
    private var iceTransportPolicy: RTCIceTransportPolicy = .all
    private var dataChannels: [RoomDataChannel] = RoomVideoSender.parseDataChannels(nil)
    private var source: RTCVideoSource?
    private var capturer: RTCVideoCapturer?
    private var track: RTCVideoTrack?
    private var captureToken: ActorSurfaceStreamToken?
    private var trackedWindowID: CGWindowID?
    private var trackedDisplayID: CGDirectDisplayID?
    private var lastBounds: RoomSurfaceBounds?
    private var boundsBusy = false
    private var tickCount = 0
    /// Pictures go from the capture queue to WebRTC through this sink, never through the main actor.
    private var sink: RoomPictureSink?

    public init(
        captureBackend: any ActorSurfaceBufferCaptureBackend = ScreenCaptureKitSurfaceBackend.shared,
        room: any RoomVideoRoomTransport = URLSessionRoomVideoTransport(),
        personKeyFile: URL? = nil,
        guestKeys: URL? = nil
    ) {
        _ = Self.sslReady
        self.guestKeys = guestKeys
        personKey = Task.detached { personKeyFile.flatMap { try? RoomPersonKey.kept(in: $0) } }
        self.captureBackend = captureBackend
        self.room = room
        self.factory = RTCPeerConnectionFactory(
            encoderFactory: RTCDefaultVideoEncoderFactory(),
            decoderFactory: RTCDefaultVideoDecoderFactory()
        )
    }

    /// Starts capture and the room. Returns false, and sends nothing, when there is no key or the chosen
    /// screen or app is not there.
    public func start(target: Target, onStopped: @escaping @Sendable (String) -> Void) async -> Bool {
        guard !target.e2eeKey.isEmpty else { return false }
        stop()
        // The choice the capture starts with. A choice made while it starts is applied once the stream exists.
        keepOutNow = target.keepOut
        let run = UUID()
        self.run = run
        self.target = target
        self.onStopped = onStopped
        isRunning = true

        let source = factory.videoSource(forScreenCast: true)
        self.source = source
        let capturerRef = RTCVideoCapturer(delegate: source)
        capturer = capturerRef
        track = factory.videoTrack(with: source, trackId: "xdive-screen")

        let chosen = target.scopeTarget?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let pictures = RoomPictureSink { buffer, timeStampNs in
            let frame = RTCVideoFrame(
                buffer: RTCCVPixelBuffer(pixelBuffer: buffer),
                rotation: ._0,
                timeStampNs: timeStampNs
            )
            source.capturer(capturerRef, didCapture: frame)
        }
        sink = pictures
        // Runs on the capture queue: no main-actor hop, so a busy interface cannot stall the picture.
        let onBuffer: @Sendable (CVPixelBuffer) -> Void = { buffer in pictures.push(buffer) }
        let onEnded: @Sendable (String) -> Void = { [weak self] why in
            Task { @MainActor in self?.end(run, because: why) }
        }
        var token: ActorSurfaceStreamToken?
        if target.scopeID == "window" {
            let windows = await captureBackend.listWindowCandidates()
            // The window the owner picked, by its id. A window that is gone shares nothing; it never moves to another.
            if let window = RoomWindowChoice.pick(chosen, in: windows, excludingBundleID: Bundle.main.bundleIdentifier) {
                trackedWindowID = window.windowID
                token = await captureBackend.startWindowBufferStream(
                    actorID: target.actorID, candidate: window, maxEdgePx: Self.maxEdgePx, maxFPS: Self.maxFPS,
                    onBuffer: onBuffer, onEnded: onEnded
                )
            }
        } else if let displayID = Self.displayID(scopeID: target.scopeID, scopeTarget: target.scopeTarget) {
            trackedDisplayID = displayID
            token = await captureBackend.startDisplayBufferStream(
                actorID: target.actorID, displayID: displayID, label: chosen.isEmpty ? "Shared Screen" : chosen,
                maxEdgePx: Self.maxEdgePx, maxFPS: Self.maxFPS, keepOut: target.keepOut, onBuffer: onBuffer, onEnded: onEnded
            )
        }
        // Stopped while capture was starting: a stream that just began is stopped too.
        guard run == self.run, let token else {
            token?.stop()
            if run == self.run { stop() }
            return false
        }
        captureToken = token
        if keepOutNow != target.keepOut {
            // The choice changed while the capture was starting: the filter it began with is out of date.
            sink?.hold()
            Task { @MainActor [weak self] in await self?.applyKeepOut() }
        }
        startKeepOutWatch()
        openRoom(target, run: run)
        return true
    }

    /// Joins the room this link opens. Nothing of this Mac is shown; the others' screens arrive in `onScreens`.
    public func join(_ link: RoomFragmentLink, onStopped: @escaping @Sendable (String) -> Void) {
        stop()
        let run = UUID()
        self.run = run
        let target = Target(
            signalOrigin: link.origin, roomID: link.roomID, surfaceID: "", actorID: "", hostToken: link.token,
            e2eeKey: link.keyBase64URL, scopeID: "", scopeTarget: nil
        )
        self.target = target
        self.onStopped = onStopped
        hostFingerprint = link.hostFingerprint
        personKey = Task.detached { [guestKeys] in
            guard let guestKeys, let host = link.hostFingerprint else { return nil }
            return try? RoomPersonKey.kept(for: host, in: guestKeys)
        }
        isRunning = true
        openRoom(target, run: run)
    }

    /// The owner's keep-out choice for a whole-screen share: applied now, and looked at again when apps open or close
    /// and on a slow check (a new app's first window). A failure stops the share; the old filter is never kept.
    public func setKeepOut(_ inputs: ScreenKeepOutInputs) {
        if inputs != keepOutNow { sink?.hold() }
        keepOutNow = inputs
        Task { @MainActor [weak self] in await self?.applyKeepOut() }
    }

    private func applyKeepOut() async {
        await keepOutApplier.request(keepOutNow)
    }

    /// Applies the newest keep-out choice, one at a time. A failure stops the share, and the old filter is never kept.
    private lazy var keepOutApplier = ScreenKeepOutApplier(
        apply: { [weak self] inputs in
            guard let self, let token = self.captureToken else { return nil }
            let why = await token.updateKeepOut(inputs)
            // Another share began meanwhile: this answer is not about it.
            guard self.captureToken === token else { return nil }
            if let why { return why }
            // Pictures wait for the newest filter: release only when no newer choice is waiting to be applied.
            if self.keepOutNow == inputs, let sink = self.sink {
                sink.release()
                // Nothing moves on the screen: people who join late still get a picture.
                if sink.latestPicture() == nil { await token.sendStill() }
            }
            return nil
        },
        onFailure: { [weak self] why in
            guard let self, let run = self.run else { return }
            self.end(run, because: why)
        }
    )

    private func startKeepOutWatch() {
        stopKeepOutWatch()
        let center = NSWorkspace.shared.notificationCenter
        keepOutWatch = [NSWorkspace.didLaunchApplicationNotification, NSWorkspace.didTerminateApplicationNotification].map { name in
            center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in await self?.applyKeepOut() }
            }
        }
        keepOutTimer = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(5))
                await self?.applyKeepOut()
            }
        }
    }

    private func stopKeepOutWatch() {
        let center = NSWorkspace.shared.notificationCenter
        keepOutWatch.forEach { center.removeObserver($0) }
        keepOutWatch = []
        keepOutTimer?.cancel()
        keepOutTimer = nil
    }

    /// Ends capture, the room connection and every connection. Nothing is sent after this.
    public func stop() {
        if isGuest { others.clear() }
        (isTalking, voice, drawn) = (false, nil, [])
        names.removeAll()
        earlyAddresses = RoomEarlyAddresses()
        run = nil
        isRunning = false
        target = nil
        onStopped = nil
        stopKeepOutWatch()
        keepOutNow = ScreenKeepOutInputs()
        captureToken?.stop()
        captureToken = nil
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
        joinStarted = false
        mayPoint = false
        ready = false
        pendingEvents = []
        iceServers = []
        source = nil
        capturer = nil
        track = nil
        trackedWindowID = nil
        trackedDisplayID = nil
        lastBounds = nil
        boundsBusy = false
        tickCount = 0
        sink?.close()
        sink = nil
    }

    /// What the sender counts for the measurement: pictures in and handed to WebRTC, and each connection's outbound video stats.
    public func statsSnapshot() async -> [String: Any] {
        var snapshot: [String: Any] = [:]
        if let counts = sink?.counts() {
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
    /// half second the surface bounds are checked against the window or display.
    private func tick() {
        keepPictureAlive()
        for link in links.values where link.checked { flushLanes(link) }
        tickCount += 1
        if tickCount % 5 == 0, captureToken != nil, let target {
            Task { @MainActor in await self.checkBounds(target) }
        }
    }

    private func keepPictureAlive() {
        sink?.resendIfDue()
    }

    // MARK: Surface bounds

    /// Sends the surface again when its place or size on the desktop changed. The daemon keeps the new bounds.
    private func checkBounds(_ target: Target) async {
        guard !boundsBusy else { return }
        boundsBusy = true
        defer { boundsBusy = false }
        let current = run
        guard let bounds = await currentBounds(), current == run, bounds != lastBounds else { return }
        lastBounds = bounds
        onSurfaceMoved?(bounds.frame)
        var spec = target.surface
        spec["bounds"] = bounds.dictionary
        spec["width"] = bounds.widthPt
        spec["height"] = bounds.heightPt
        spec["op"] = "surface_publish"
        spec["room_id"] = target.roomID
        await daemon(spec)
    }

    private func currentBounds() async -> RoomSurfaceBounds? {
        guard let latest = sink?.latestPicture() else { return nil }
        let streamW = CVPixelBufferGetWidth(latest)
        let streamH = CVPixelBufferGetHeight(latest)
        // Windows and displays both come from the window server, with the origin at the top left of the main display.
        if let windowID = trackedWindowID {
            guard let frame = Self.windowFrame(windowID) else { return nil }
            return RoomSurfaceBounds(
                originX: Int(frame.minX.rounded()), originY: Int(frame.minY.rounded()),
                widthPt: Int(frame.width.rounded()), heightPt: Int(frame.height.rounded()),
                backingScale: Self.backingScale(x: frame.midX, y: frame.midY), streamW: streamW, streamH: streamH
            )
        }
        guard let displayID = trackedDisplayID else { return nil }
        let frame = CGDisplayBounds(displayID)
        guard frame.width > 0, frame.height > 0 else { return nil }
        return RoomSurfaceBounds(
            originX: Int(frame.minX.rounded()), originY: Int(frame.minY.rounded()),
            widthPt: Int(frame.width.rounded()), heightPt: Int(frame.height.rounded()),
            backingScale: Double(Self.screen(displayID: displayID)?.backingScaleFactor ?? 2), streamW: streamW, streamH: streamH
        )
    }

    /// One window's frame, read for that window alone (not the whole window list). Nil when the window is gone.
    nonisolated static func windowFrame(_ windowID: CGWindowID) -> CGRect? {
        guard let info = CGWindowListCopyWindowInfo([.optionIncludingWindow], windowID) as? [[String: Any]],
              let bounds = info.first?[kCGWindowBounds as String] as? [String: Any] else { return nil }
        return CGRect(dictionaryRepresentation: bounds as CFDictionary)
    }

    // MARK: Room

    private func openRoom(_ target: Target, run: UUID) {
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
        let room = self.room
        roomTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                do {
                    try await room.readEvents(
                        origin: target.signalOrigin,
                        roomID: target.roomID,
                        token: target.hostToken,
                        onOpen: { Task { @MainActor in
                            self?.streamOpened(target, run: run)
                            self?.reconnectWait = 0.25
                        } },
                        onEvent: { name, data in
                            // A removal is applied at once, ahead of the queue, so the person stops seeing the screen now.
                            if Self.isRemoval(name, data) {
                                Task { @MainActor in self?.removeNow(name, data, run: run) }
                            } else {
                                continuation.yield(RoomEvent(name: name, data: data))
                            }
                        }
                    )
                } catch is RoomVideoRoomGone {
                    self?.end(run, because: Self.roomClosed)
                    return
                } catch {}
                guard let self, !Task.isCancelled else { return }
                try? await Task.sleep(for: .milliseconds(Int(self.reconnectWait * 1000)))
                self.reconnectWait = min(self.reconnectWait * 2, 4)
            }
        }
    }

    /// Joins once the event stream is open, so nothing announced during the join is missed (as viewer.js does).
    private func streamOpened(_ target: Target, run: UUID) {
        guard run == self.run, !joinStarted else { return }
        joinStarted = true
        Task { @MainActor in await self.joinRoom(target, run: run) }
    }

    private func joinRoom(_ target: Target, run: UUID) async {
        var attempt = 0.0
        while run == self.run, !ready {
            do {
                let joined = try await room.call(
                    origin: target.signalOrigin, method: "POST", path: Self.path(target, "join"),
                    token: target.hostToken, body: [:]
                )
                guard run == self.run else { return }
                let snapshot = joined["snapshot"] as? [String: Any] ?? [:]
                let transport = snapshot["transport"] as? [String: Any] ?? [:]
                selfID = (joined["peer"] as? [String: Any])?["actor_id"] as? String ?? target.actorID
                mayPoint = Self.mayPoint(joined["peer"] as? [String: Any])
                hostID = snapshot["host_actor"] as? String
                var servers = transport["ice_servers"] as? [[String: Any]] ?? []
                var policy = transport["ice_transport_policy"] as? String ?? "all"
                do {
                    // The relay details viewer.js reads from ice-credentials, with the snapshot as the fallback.
                    let creds = try await room.call(
                        origin: target.signalOrigin, method: "GET", path: Self.path(target, "ice-credentials"),
                        token: target.hostToken, body: nil
                    )
                    servers = creds["ice_servers"] as? [[String: Any]] ?? servers
                    policy = creds["ice_transport_policy"] as? String ?? policy
                } catch is RoomVideoRoomGone {
                    throw RoomVideoRoomGone()
                } catch {}
                iceServers = servers.map(Self.iceServer)
                iceTransportPolicy = policy == "relay" ? .relay : .all
                dataChannels = Self.parseDataChannels(transport["data_channels"] as? [String: Any])
                ready = true
                for peer in snapshot["peers"] as? [[String: Any]] ?? [] { announce(peer) }
                let queued = pendingEvents
                pendingEvents = []
                for event in queued { await receive(event, run: run) }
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

    private func receive(_ event: RoomEvent, run: UUID) async {
        guard run == self.run else { return }
        guard ready else {
            pendingEvents.append(event)
            return
        }
        if event.name.hasPrefix("webrtc.") {
            // Each person's offers, answers and candidates run in their own ordered queue: a slow person delays nobody else.
            if let from = event.data["from_actor"] as? String, from != selfID {
                personQueues.submit(RoomPersonWork(run: run, event: event), key: from)
            }
            return
        }
        let data = event.data
        switch event.name {
        case "room.snapshot":
            let peers = data["peers"] as? [[String: Any]] ?? []
            // Whoever left while our own line was down is not on the list, and nobody told us.
            let here = Set(peers.compactMap { $0["actor_id"] as? String })
            for link in links.values where !here.contains(link.remoteID) { personLeft(link.remoteID, session: link.session) }
            for peer in peers { announce(peer) }
        case "peer.joined":
            if let peer = data["peer"] as? [String: Any] { announce(peer) }
        case "peer.left":
            if let id = data["actor_id"] as? String { personLeft(id, session: data["session_id"] as? String) }
        case "acl.updated":
            guard let id = data["actor_id"] as? String else { break }
            if id == selfID { mayPoint = Self.mayPoint(data) } else if isGuest { others.people[id]?.mayPoint = Self.mayPoint(data) }
            if !mayPoint, isGuest { setTalking(false) }
        default:
            break
        }
    }

    /// One person's offer, answer or candidate, applied in the order it arrived for that person.
    private func handleWebRTC(_ event: RoomEvent, run: UUID) async {
        guard run == self.run else { return }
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

    /// After an await: the share still runs, and this person was not removed and still has this connection.
    private func stillLinked(_ link: RoomViewerLink) -> Bool {
        run != nil && !refused.contains(link.remoteID) && links[link.remoteID] === link
    }

    /// A person's display name in this room, from the room's list. Never taken from a message.
    public func displayName(of actorID: String) -> String? { names[actorID] }

    private func announce(_ peer: [String: Any]) {
        guard isRunning, let id = peer["actor_id"] as? String, id != selfID, !refused.contains(id) else { return }
        if let name = peer["display_name"] as? String, !name.isEmpty { names[id] = name }
        if isGuest { others.people[id] = .init(name: names[id], mayPoint: peer["is_host"] as? Bool == true || Self.mayPoint(peer)) }
        let session = peer["session_id"] as? String
        if let link = links[id], link.session == session { link.leftRoom = false }
        let opens = RoomPeerRules.opensPair(selfID: selfID, remoteID: id)
        switch RoomPeerRules.announce(opensPair: opens, current: links[id]?.snapshot, peerSession: session) {
        case .connect:
            linkFor(id, session: session, connectionID: nil, opens: opens)
        case .restartIce:
            links[id]?.pc.restartIce()
        case .offerAgain:
            if let link = links[id] { armOfferWatch(link, ms: 300) }
        case .nothing:
            break
        }
    }

    /// The connection for this person, session and connection id. The side that opens a pair picks the id;
    /// the other side takes it from the offer.
    @discardableResult
    private func linkFor(_ id: String, session: String?, connectionID: String?, opens: Bool) -> RoomViewerLink? {
        if let current = links[id], current.session == session, current.pc.connectionState != .closed,
           connectionID == nil || current.connectionID == connectionID {
            return current
        }
        if let old = links[id] { offers.close(old.connectionID) }
        let link = RoomViewerLink(
            remoteID: id, session: session, connectionID: connectionID ?? RoomViewerLink.randomID(),
            initiator: opens, owner: self
        )
        let config = RTCConfiguration()
        config.iceServers = iceServers
        config.iceTransportPolicy = iceTransportPolicy
        config.sdpSemantics = .unifiedPlan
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
            ensureVideoSender(link)
        }
        return link
    }

    /// Adds this person's video sender with no track yet. Nothing is sent until the answer is checked.
    @discardableResult
    private func ensureVideoSender(_ link: RoomViewerLink) -> Bool {
        guard link.videoSender == nil, let surfaceID = target?.surfaceID, !surfaceID.isEmpty else { return false }
        let ini = RTCRtpTransceiverInit()
        ini.direction = .sendOnly
        ini.streamIds = [surfaceID]
        guard let transceiver = link.pc.addTransceiver(of: .video, init: ini) else { return false }
        try? transceiver.setCodecPreferences(Self.codecPreferences(factory), error: ())
        link.videoSender = transceiver.sender
        sizePicture(link)
        if let startBitrateBps { link.pc.setBweMinBitrateBps(nil, currentBitrateBps: NSNumber(value: startBitrateBps), maxBitrateBps: nil) }
        return true
    }

    /// In full, small or not at all, on this person's connection only.
    private func sizePicture(_ link: RoomViewerLink) {
        guard let sender = link.videoSender else { return }
        let picture = sink?.latestPicture().map { max(CVPixelBufferGetWidth($0), CVPixelBufferGetHeight($0)) } ?? Self.maxEdgePx
        let parameters = sender.parameters
        for encoding in parameters.encodings {
            link.pictureSize.set(encoding, longestSide: Double(picture), maxFPS: Self.maxFPS, maxBitrateBps: maxBitrateBps)
        }
        parameters.degradationPreference = NSNumber(value: RTCDegradationPreference.maintainFramerate.rawValue)
        sender.parameters = parameters
    }

    private func gate(_ link: RoomViewerLink) {
        link.videoSender?.track = RoomPeerRules.pictureSender(verified: link.verified, track: track)
    }

    private func negotiate(_ link: RoomViewerLink) async {
        guard isRunning, let target, !link.makingOffer, !link.answering, link.pc.connectionState != .closed else { return }
        // The run this offer belongs to, taken before the first await: a reply for an old share must not end a new one.
        let owned = run
        link.makingOffer = true
        defer { link.makingOffer = false }
        do {
            try await link.pc.setLocal()
            guard let offer = link.pc.localDescription else { return }
            let sig = try RoomSdpSigner.sdpSignature(
                RoomSdpMessage(roomID: target.roomID, fromActor: selfID, toActor: link.remoteID, direction: "offer",
                               kind: "p2p", connID: link.connectionID, offerSig: nil, sdp: offer.sdp),
                rootKey: target.e2eeKey
            )
            let proof = await proof(roomID: target.roomID, sdpSig: sig)
            guard stillLinked(link) else { return }
            link.offerSig = sig
            _ = try await post(target, "offer", proof.merging([
                "to_actor": link.remoteID,
                "surface_id": target.surfaceID,
                "sdp": ["type": "offer", "sdp": offer.sdp],
                "sdp_sig": sig,
                "conn_id": link.connectionID,
                "conn_kind": "p2p",
                "offer_sig": NSNull(),
            ] as [String: Any]) { _, own in own })
            armOfferWatch(link, ms: 6000)
        } catch is RoomVideoRoomGone {
            if let owned { end(owned, because: Self.roomClosed) }
        } catch {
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
        return isTrue
    }

    /// No answer in time: offer again. A person who never answers is offered to a few times, then left alone.
    private func armOfferWatch(_ link: RoomViewerLink, ms: Int) {
        link.offerWatch?.cancel()
        link.offerWatch = Task { @MainActor [weak self, weak link] in
            try? await Task.sleep(for: .milliseconds(ms))
            guard !Task.isCancelled, let self, let link, self.links[link.remoteID] === link else { return }
            link.offerTries += 1
            guard link.offerTries <= 10 else { return }
            if link.pc.signalingState == .haveLocalOffer || link.pc.signalingState == .stable {
                await self.negotiate(link)
            }
        }
    }

    private func handleOffer(_ data: [String: Any]) async {
        guard let target, let from = data["from_actor"] as? String, from != selfID, !refused.contains(from),
              let sdp = Self.sdpText(data["sdp"]) else { return }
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
        let fromSession = data["from_session"] as? String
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
            if let body = offers.answer(connID, sig) { _ = try? await post(target, "answer", body) }
            return
        }
        guard verdict == .process else { return }
        var answered = false
        defer { if !answered { offers.abandon(connID, sig) } }

        guard let link = linkFor(from, session: fromSession, connectionID: connID,
                                 opens: RoomPeerRules.opensPair(selfID: selfID, remoteID: from)) else { return }
        link.checked = true
        guard RoomPeerRules.offerAction(polite: !link.initiator, makingOffer: link.makingOffer,
                                        stable: link.pc.signalingState == .stable) == .apply else { return }
        link.answering = true
        link.offerWatch?.cancel()
        do {
            try await link.pc.setRemote(RTCSessionDescription(type: .offer, sdp: sdp))
            await flushIce(link)
            try await link.pc.setLocal()
            guard stillLinked(link) else {
                link.answering = false
                return
            }
            guard let answer = link.pc.localDescription else {
                link.answering = false
                return
            }
            let sigOut = try RoomSdpSigner.sdpSignature(
                RoomSdpMessage(roomID: target.roomID, fromActor: selfID, toActor: from, direction: "answer",
                               kind: kind, connID: connID, offerSig: sig, sdp: answer.sdp),
                rootKey: target.e2eeKey
            )
            let body = await proof(roomID: target.roomID, sdpSig: sigOut).merging([
                "to_actor": from,
                "sdp": ["type": "answer", "sdp": answer.sdp],
                "sdp_sig": sigOut,
                "conn_id": connID,
                "conn_kind": kind,
                "offer_sig": sig,
            ] as [String: Any]) { _, own in own }
            offers.finish(connID, sig, answer: body)
            answered = true
            if stillLinked(link) { _ = try? await post(target, "answer", body) }
        } catch {
            link.answering = false
            return
        }
        link.answering = false
        // Removed while the answer was posted: nothing more is set up for them.
        guard stillLinked(link) else { return }
        // Our own video goes out in an offer of its own after this answer, as viewer.js does.
        if ensureVideoSender(link) { await negotiate(link) }
        gate(link)
        sendVoice(link)
    }

    private func handleAnswer(_ data: [String: Any]) async {
        guard let target, let from = data["from_actor"] as? String, from != selfID, !refused.contains(from),
              let sdp = Self.sdpText(data["sdp"]), let link = links[from],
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
        link.checked = true
        link.offerWatch?.cancel()
        await flushIce(link)
        link.verified = true
        gate(link)
        sendVoice(link)
    }

    private func handleIce(_ data: [String: Any]) async {
        guard let from = data["from_actor"] as? String, from != selfID, !refused.contains(from),
              let entry = data["candidate"] as? [String: Any], let sdp = entry["candidate"] as? String else { return }
        let candidate = RTCIceCandidate(
            sdp: sdp,
            sdpMLineIndex: Int32((entry["sdpMLineIndex"] as? NSNumber)?.intValue ?? 0),
            sdpMid: entry["sdpMid"] as? String
        )
        let session = data["from_session"] as? String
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

    /// A person's connection ends: it closes, and the daemon is told who left (and whether they were removed).
    private func dropLink(_ id: String, removed: Bool) {
        names[id] = nil
        earlyAddresses.forget(id)
        guard let link = links[id] else { return }
        offers.close(link.connectionID)
        personQueues.cancel(id)
        links.remove(id)
        tellScreens()
        if isGuest { others.gone(id, removed: removed) }
        if let target {
            frameSink(.personLeft(roomID: target.roomID, actorID: id, removed: removed))
        }
    }

    // MARK: Room messages (room-messages.md)

    private func attach(_ channel: RTCDataChannel, to link: RoomViewerLink) {
        channel.delegate = link
        link.dataChannels.append(channel)
        let lane = dataChannels.count > 1 && channel.label == dataChannels[1].label ? "control" : "cursor"
        link.lanes[lane] = channel
        if lane == "control" { link.queuedControl = drawn.map(\.text) + link.queuedControl }
        flushLanes(link)
    }

    /// The daemon's message for friends: to one person, or to everyone (toActor nil). The cursor lane keeps only
    /// the newest message per person; the control lane keeps every message, in order. Nothing goes to a person
    /// whose connection has not been checked.
    public func deliverRoomMessage(toActor: String?, fromActor: String?, lane: String, payload: String) {
        guard isRunning else { return }
        let recipients = RoomFrames.recipients(toActor: toActor, people: links.values.map { (id: $0.remoteID, checked: $0.checked) })
        for link in links.values where recipients.contains(link.remoteID) {
            switch lane {
            case "cursor":
                link.cursor.record(actor: fromActor ?? "", payload: payload, now: Self.now())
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
        case at(CGPoint)
        /// The pointer left the picture, last seen here.
        case left(CGPoint)
        case drew(id: String, [CGPoint])
        case tookBack(id: String)
    }

    /// The host let this person point and draw. False for somebody who may only watch, and until the room answers.
    public private(set) var mayPoint = false
    /// This guest's own lines that are still there, sealed: whoever comes later gets them too.
    private var drawn: [(id: String, text: String)] = []
    /// Counts up for as long as this sender lives, so no sealed message reuses a number.
    private var sealedCount = 0

    private static func mayPoint(_ peer: [String: Any]?) -> Bool {
        ["draw", "control"].contains(peer?["acl_mode"] as? String)
    }

    /// Shows everybody in the room what this person did on this screen, in the page's own shapes, sealed with the room's key.
    public func show(_ pointing: Pointing, on screen: RoomScreen) {
        guard isRunning, mayPoint, let target, let key = RoomFragmentLink.base64URLDecode(target.e2eeKey) else { return }
        var event: [String: Any] = ["actor_id": selfID, "surface_id": screen.surfaceID]
        var lane = "control"
        switch pointing {
        case .at(let place), .left(let place):
            lane = "cursor"
            event["kind"] = "cursor"
            event["u"] = place.x
            event["v"] = place.y
            if case .left = pointing { event["gone"] = true }
        case .drew(let id, let points):
            event["kind"] = "stroke"
            event["item_id"] = id
            event["points"] = points.map { ["u": $0.x, "v": $0.y] }
        case .tookBack(let id):
            event["kind"] = "erase"
            event["item_id"] = id
        }
        sealedCount += 1
        guard let plain = try? JSONSerialization.data(withJSONObject: ["type": "overlay.event", "event": event]),
              let envelope = try? RoomDataSeal.seal(
                  plain, keyData: key, roomID: target.roomID, surfaceID: screen.surfaceID, actorID: selfID, seq: sealedCount),
              let sealed = try? JSONSerialization.jsonObject(with: JSONEncoder().encode(envelope)),
              let wire = try? JSONSerialization.data(withJSONObject: ["encrypted": true, "envelope": sealed])
        else { return }
        let text = String(decoding: wire, as: UTF8.self)
        switch pointing {
        case .drew(let id, _): drawn.append((id, text))
        case .tookBack(let id): drawn.removeAll { $0.id == id }
        case .at, .left: break
        }
        deliverRoomMessage(toActor: nil, fromActor: selfID, lane: lane, payload: text)
    }

    private func flushLanes(_ link: RoomViewerLink) {
        if let channel = link.lanes["control"], channel.readyState == .open {
            while !link.queuedControl.isEmpty {
                for part in RoomParts.split(link.queuedControl.removeFirst(), id: UUID().uuidString) {
                    _ = channel.sendData(RTCDataBuffer(data: Data(part.utf8), isBinary: false))
                }
            }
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
        guard isRunning, link.checked, let target, case .whole(let text) = link.joiner.accept(text, at: Self.now() * 1000) else { return }
        let key = RoomFragmentLink.base64URLDecode(target.e2eeKey)
        if let key, let said = RoomOthers.open(text, roomID: target.roomID, key: key),
           let size = RoomPictureSize.asked(in: said, for: target.surfaceID) {
            guard size != link.pictureSize else { return }
            link.pictureSize = size
            sizePicture(link)
            sink?.restartStill() // it comes back at once, also when nothing moves on it
        } else if isGuest, let key {
            others.heard(text, from: link.remoteID, roomID: target.roomID, key: key)
        } else {
            frameSink(.messageIn(roomID: target.roomID, fromActor: link.remoteID, payload: text))
        }
    }

    /// This Mac watches in somebody else's room, and shares nothing of its own.
    private var isGuest: Bool { target?.surfaceID.isEmpty == true }
    /// What the others point at and draw while this Mac is a guest. On the host's Mac the daemon does that.
    public private(set) lazy var others = RoomOthers()

    // MARK: Voice

    /// This person's microphone goes to everybody they are connected to. The others' voices play by themselves.
    public private(set) var isTalking = false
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
        guard isRunning, !link.answering else { return }
        Task { @MainActor in await self.negotiate(link) }
    }

    func linkFoundCandidate(_ link: RoomViewerLink, _ candidate: RTCIceCandidate) {
        guard let target, isRunning else { return }
        let body: [String: Any] = [
            "to_actor": link.remoteID,
            "candidate": [
                "candidate": candidate.sdp,
                "sdpMid": candidate.sdpMid ?? "",
                "sdpMLineIndex": Int(candidate.sdpMLineIndex),
            ],
        ]
        Task { @MainActor in _ = try? await self.post(target, "ice", body) }
    }

    func linkOpenedChannel(_ link: RoomViewerLink, _ channel: RTCDataChannel) {
        guard isRunning, links[link.remoteID] === link else { return }
        attach(channel, to: link)
    }

    func channelStateChanged(_ link: RoomViewerLink) {
        flushLanes(link)
    }

    func channelReceived(_ link: RoomViewerLink, _ text: String) {
        received(link, text)
    }

    func linkStateChanged(_ link: RoomViewerLink, _ state: RTCPeerConnectionState) {
        guard isRunning, links[link.remoteID] === link else { return }
        if link.leftRoom, state == .disconnected || state == .failed {
            dropLink(link.remoteID, removed: false)
            return
        }
        switch state {
        case .connected:
            link.offerTries = 0
            link.disconnectWatch?.cancel()
            link.failWatch?.cancel()
            sink?.restartStill()
        case .disconnected:
            link.disconnectWatch?.cancel()
            link.disconnectWatch = Task { @MainActor [weak link] in
                try? await Task.sleep(for: .seconds(3))
                guard !Task.isCancelled, let link, link.pc.connectionState == .disconnected else { return }
                link.pc.restartIce()
            }
        case .failed:
            // The restart runs first. Only if the connection is still failed after the grace period does the person
            // count as left, and then the side that opens the pair starts a new connection while they are still here.
            link.failWatch?.cancel()
            link.failWatch = Task { @MainActor [weak self, weak link] in
                link?.pc.restartIce()
                try? await Task.sleep(for: .seconds(RoomPeerRules.failureGrace))
                guard !Task.isCancelled, let self, let link, self.links[link.remoteID] === link,
                      link.pc.connectionState == .failed else { return }
                let id = link.remoteID
                let session = link.session
                let reconnects = RoomPeerRules.reconnectsAfterFailure(opensPair: link.initiator)
                self.dropLink(id, removed: false)
                if reconnects {
                    try? await Task.sleep(for: .seconds(1))
                    self.reconnect(id, session: session)
                }
            }
        default:
            break
        }
    }

    /// Someone closed the room. If the two of us are still connected, only their line to the server is gone: the
    /// picture goes on until our own connection ends too. Without this, the Mac goes on calling people who left.
    private func personLeft(_ id: String, session: String?) {
        guard id != selfID, let link = links[id] else {
            names[id] = nil
            earlyAddresses.forget(id)
            return
        }
        guard link.session == session else { return }
        if link.pc.connectionState == .connected { link.leftRoom = true } else { dropLink(id, removed: false) }
    }

    /// The opening side starts a new connection to someone who is still in the room (as announce does).
    private func reconnect(_ id: String, session: String?) {
        guard isRunning, !refused.contains(id), links[id] == nil else { return }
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
                            token: target.hostToken, body: body)
    }

    // MARK: Helpers

    static func path(_ target: Target, _ route: String) -> String {
        let id = target.roomID.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? target.roomID
        return "rooms/\(id)/\(route)"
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

    /// VP9 first, then VP8: the browser answers with the first one it can play.
    static func codecPreferences(_ factory: RTCPeerConnectionFactory) -> [RTCRtpCodecCapability] {
        let all = factory.rtpSenderCapabilities(forKind: "video").codecs
        return ["VP9", "VP8"].flatMap { name in all.filter { $0.name.uppercased() == name } }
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
    let initiator: Bool
    let connectionID: String
    weak var owner: RoomVideoSender?
    var pc: RTCPeerConnection!
    var makingOffer = false
    var answering = false
    /// The answer to our offer was checked: the picture may be sent.
    var verified = false
    /// Some offer or answer from this person was checked: messages may pass both ways.
    var checked = false
    var offerSig: String?
    var offerTries = 0
    var pendingIce: [RTCIceCandidate] = []
    /// Their line to the server ended while this connection still works.
    var leftRoom = false
    var videoSender: RTCRtpSender?
    var pictureSize = RoomPictureSize.full
    var voiceSender: RTCRtpSender?
    let joiner = RoomPartsJoiner()
    /// What this person shares with us, by surface id.
    var screens: [String: (track: RTCVideoTrack, shape: RoomScreenShape, size: CGSize?)] = [:]
    var dataChannels: [RTCDataChannel] = []
    /// The open channels by lane: "cursor" and "control".
    var lanes: [String: RTCDataChannel] = [:]
    /// The newest cursor per person on this connection (see RoomCursorLane).
    var cursor = RoomCursorLane()
    var queuedControl: [String] = []
    var offerWatch: Task<Void, Never>?
    var disconnectWatch: Task<Void, Never>?
    /// The restart and wait after a failed connection (see linkStateChanged).
    var failWatch: Task<Void, Never>?

    init(remoteID: String, session: String?, connectionID: String, initiator: Bool, owner: RoomVideoSender) {
        self.remoteID = remoteID
        self.session = session
        self.connectionID = connectionID
        self.initiator = initiator
        self.owner = owner
        super.init()
    }

    var snapshot: RoomLinkSnapshot {
        RoomLinkSnapshot(
            session: session,
            state: RoomLinkState(pc.connectionState),
            haveLocalOffer: pc.signalingState == .haveLocalOffer
        )
    }

    func closeLink() {
        offerWatch?.cancel()
        disconnectWatch?.cancel()
        for channel in dataChannels {
            channel.delegate = nil
            channel.close()
        }
        dataChannels = []
        lanes = [:]
        videoSender = nil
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
        Task { @MainActor in owner?.linkOpenedChannel(self, dataChannel) }
    }

    func dataChannelDidChangeState(_ dataChannel: RTCDataChannel) {
        Task { @MainActor in owner?.channelStateChanged(self) }
    }

    func dataChannel(_ dataChannel: RTCDataChannel, didReceiveMessageWith buffer: RTCDataBuffer) {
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
