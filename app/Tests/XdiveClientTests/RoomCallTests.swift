import enum CaptureTheScreen.MacCaptureError
import CoreVideo
import Foundation
import Testing
@preconcurrency import WebRTC
import XdiveCore
import XdiveRoomKit
@testable import XdiveClient

/// A room in memory: what one person sends, the one it is for gets, as the room's server passes it on. A person's pass is their id.
private final class MemoryRoom: RoomVideoRoomTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var tell: [String: @Sendable (String, [String: Any]) -> Void] = [:]
    private var here: [String] = []
    private var confirmed: [[String: Any]] = []
    func setConfirmed(_ peers: [[String: Any]]) { lock.withLock { confirmed = peers } }
    private var blockSnapshot = false
    private var snapshotGates: [AsyncStream<Void>.Continuation] = []
    var waitingForSnapshot: Bool { lock.withLock { !snapshotGates.isEmpty } }
    func suspendSnapshot() { lock.withLock { blockSnapshot = true } }
    func resumeSnapshot() {
        let gates = lock.withLock { () -> [AsyncStream<Void>.Continuation] in
            blockSnapshot = false
            defer { snapshotGates.removeAll() }
            return snapshotGates
        }
        for gate in gates { gate.finish() }
    }
    private func waitForSnapshot() async {
        let (wait, signal) = AsyncStream<Void>.makeStream()
        if lock.withLock({
            guard blockSnapshot else { return false }
            snapshotGates.append(signal)
            return true
        }) {
            for await _ in wait {}
        }
    }
    private var cutOff: String?
    private var unsent = 0
    private var streams: [String: AsyncStream<Void>.Continuation] = [:]
    private var generation = 0
    private var relayStops = 0
    private var joins = 0
    private var asks = 0
    private var visits = [String]()
    private var broken = false
    private var offer: [String: Any]?
    private var offersByActor: [String: Int] = [:]
    private var answersByActor: [String: Int] = [:]
    private var blockPosts: Set<String> = []
    private var failedPosts: Set<String> = []
    private var postGates: [String: [AsyncStream<Void>.Continuation]] = [:]
    private var holdDeliveries: Set<String> = []
    private var heldDeliveries: [String: [(String, [String: Any])]] = [:]
    private let ttl: Double
    private let retryJoin: Bool
    private let crossing: Bool
    private let breakFirstStream: Bool
    private let snapshotOnReconnect: Bool
    private let joinAcl: String?
    private let firstSelfOverride: (session: String, acl: String)?
    private let initialJoinedAt: Int
    private let dropIce: Bool
    init(ttl: Double = 0, retryJoin: Bool = false, crossing: Bool = false, breakFirstStream: Bool = false,
         snapshotOnReconnect: Bool = false, joinAcl: String? = nil, firstSelfOverride: (session: String, acl: String)? = nil,
         initialJoinedAt: Int = 1, dropIce: Bool = false) {
        self.ttl = ttl
        self.retryJoin = retryJoin
        self.crossing = crossing
        self.breakFirstStream = breakFirstStream
        self.snapshotOnReconnect = snapshotOnReconnect
        self.joinAcl = joinAcl
        self.firstSelfOverride = firstSelfOverride
        self.initialJoinedAt = initialJoinedAt
        self.dropIce = dropIce
    }
    var order: [String] { lock.withLock { visits } }
    var relayRequests: Int { lock.withLock { asks } }
    var lastOffer: [String: Any]? { lock.withLock { offer } }
    func offerCount(from id: String) -> Int { lock.withLock { offersByActor[id, default: 0] } }
    func answerCount(from id: String) -> Int { lock.withLock { answersByActor[id, default: 0] } }
    func send(_ event: String, _ data: [String: Any], to id: String) {
        lock.withLock { tell[id] }?(event, data)
    }
    func sendAndDisconnect(_ event: String, _ data: [String: Any], to id: String) {
        let (line, stream) = lock.withLock { (tell[id], streams[id]) }
        line?(event, data)
        stream?.finish()
    }
    func suspendPost(_ route: String, from actor: String) {
        lock.withLock { _ = blockPosts.insert("\(route):\(actor)") }
    }
    func waitingForPost(_ route: String, from actor: String) -> Bool {
        lock.withLock { !(postGates["\(route):\(actor)"] ?? []).isEmpty }
    }
    func resumePost(_ route: String, from actor: String, fail: Bool = false) {
        let key = "\(route):\(actor)"
        let gates = lock.withLock { () -> [AsyncStream<Void>.Continuation] in
            blockPosts.remove(key)
            if fail { failedPosts.insert(key) } else { failedPosts.remove(key) }
            return postGates.removeValue(forKey: key) ?? []
        }
        for gate in gates { gate.finish() }
    }
    func holdDelivery(_ route: String, to actor: String) {
        lock.withLock { _ = holdDeliveries.insert("\(route):\(actor)") }
    }
    func hasHeldDelivery(_ route: String, to actor: String) -> Bool {
        lock.withLock { !(heldDeliveries["\(route):\(actor)"] ?? []).isEmpty }
    }
    func releaseDelivery(_ route: String, to actor: String) {
        let key = "\(route):\(actor)"
        let (line, queued) = lock.withLock { () -> ((@Sendable (String, [String: Any]) -> Void)?, [(String, [String: Any])]) in
            holdDeliveries.remove(key)
            return (tell[actor], heldDeliveries.removeValue(forKey: key) ?? [])
        }
        for (event, body) in queued { line?(event, body) }
    }
    func address(from id: String, to listener: String, session: String?, value: String) {
        var body: [String: Any] = ["from_actor": id, "candidate": ["candidate": value]]
        if let session { body["from_session"] = session }
        send("webrtc.ice", body, to: listener)
    }
    var cancelledRelays: Int { lock.withLock { relayStops } }
    func announce(_ id: String, to listener: String) {
        lock.withLock { tell[listener] }?("peer.joined", ["peer": person(id)])
    }
    func announcePeer(_ peer: [String: Any], to listener: String) {
        lock.withLock { tell[listener] }?("peer.joined", ["peer": peer])
    }
    func leave(_ id: String, for listener: String) {
        lock.withLock { tell[listener] }?("peer.left", ["actor_id": id, "session_id": "visit-\(id)"])
    }
    func leave(_ id: String, session: String?, for listener: String) {
        var body: [String: Any] = ["actor_id": id]
        if let session { body["session_id"] = session }
        lock.withLock { tell[listener] }?("peer.left", body)
    }
    private var blockRelay = false
    private var relay: AsyncStream<Void>.Continuation?
    var waitingForRelay: Bool { lock.withLock { relay != nil } }
    func suspendRelay() { lock.withLock { blockRelay = true } }
    func resumeRelay() { lock.withLock { blockRelay = false; relay?.finish(); relay = nil } }
    var openings: Int { lock.withLock { generation } }
    func disconnect(_ id: String) { lock.withLock { streams[id]?.finish() } }
    func snapshot(_ id: String, peers: [String]) {
        lock.withLock { tell[id] }?("room.snapshot", ["peers": peers.map(person)])
    }
    func snapshotPeers(_ peers: [[String: Any]], to listener: String) {
        lock.withLock { tell[listener] }?("room.snapshot", ["peers": peers])
    }
    func replace(_ id: String, for listener: String) {
        var replacement = person(id)
        replacement["session_id"] = "new-visit"
        replacement["joined_at"] = initialJoinedAt + 1
        lock.withLock { tell[listener] }?("peer.joined", ["peer": replacement])
    }
    func offerTo(_ id: String, from: String = "unrelated", session: String? = nil) {
        var body: [String: Any] = ["from_actor": from]
        if let session { body["from_session"] = session }
        lock.withLock { tell[id] }?("webrtc.offer", body)
    }
    /// How many offers could not leave the one who is cut off.
    var offersLost: Int { lock.withLock { unsent } }

    /// Nothing this person sends arrives.
    func loses(_ id: String) { lock.withLock { cutOff = id } }
    /// Restores outbound requests without sending a snapshot.
    func restores(_ id: String) { lock.withLock { if cutOff == id { cutOff = nil } } }

    /// Their line to the server is open again: the server says who is here, as it does to everybody who opens one.
    func isBack(_ id: String) {
        let (line, members) = lock.withLock { () -> ((@Sendable (String, [String: Any]) -> Void)?, [String]) in
            cutOff = nil
            return (tell[id], here)
        }
        line?("room.snapshot", ["peers": members.map(person)])
    }

    func closeRoom() {
        let listeners = lock.withLock { Array(tell.values) }
        for send in listeners { send("room.revoked", [:]) }
    }

    func restrictToWatching(_ id: String, for listener: String) {
        lock.withLock { tell[listener] }?("acl.updated", ["actor_id": id, "acl_mode": "view"])
    }

    func restrictToWatching(_ id: String) {
        let listeners = lock.withLock { Array(tell.values) }
        for send in listeners { send("acl.updated", ["actor_id": id, "acl_mode": "view"]) }
    }

    private func person(_ id: String) -> [String: Any] {
        ["actor_id": id, "session_id": "visit-\(id)", "joined_at": initialJoinedAt, "display_name": id, "acl_mode": "draw", "is_host": id == "host"]
    }

    func call(origin: URL, method: String, path: String, token: String, body: [String: Any]?) async throws -> [String: Any] {
        let route = path.split(separator: "/").last.map(String.init) ?? ""
        if route == "snapshot" {
            await waitForSnapshot()
            return ["snapshot": ["peers": lock.withLock { confirmed }]]
        }
        if route == "ice-credentials" {
            let (wait, signal) = AsyncStream<Void>.makeStream()
            if lock.withLock({ asks += 1; if blockRelay { relay = signal }; return blockRelay }) {
                for await _ in wait {}
                if Task.isCancelled { lock.withLock { relayStops += 1 } }
            }
            return ["ttl_seconds": ttl]
        }
        if route == "join" {
            let attempt = lock.withLock { visits.append("join"); joins += 1; return joins }
            if retryJoin && attempt == 1 { throw URLError(.networkConnectionLost) }
            if crossing {
                announce("host", to: token)
                replace("host", for: token)
                var newHost = person("host")
                newHost["session_id"] = "new-visit"
                return ["peer": person(token), "snapshot": ["peers": [person(token), newHost]]]
            }
            let others = lock.withLock { () -> [String] in
                defer { here.append(token) }
                return here
            }
            for other in others { lock.withLock { tell[other] }?("peer.joined", ["peer": person(token)]) }
            var selfPeer = person(token)
            if let joinAcl { selfPeer["acl_mode"] = joinAcl }
            return ["peer": selfPeer, "snapshot": ["host_actor": "host", "peers": others.map(person)]]
        }
        let isLost = lock.withLock { () -> Bool in
            guard token == cutOff else { return false }
            if route == "offer" { unsent += 1 }
            return true
        }
        if isLost { throw URLError(.notConnectedToInternet) }
        if ["offer", "answer", "ice"].contains(route), var body, let to = body["to_actor"] as? String {
            if route == "ice", dropIce { return [:] }
            // An address found early stands in the offer or answer itself.
            if dropIce, let made = body["sdp"] as? [String: String], let text = made["sdp"] {
                body["sdp"] = made.merging(["sdp": text.components(separatedBy: "\r\n").filter { !$0.hasPrefix("a=candidate:") }.joined(separator: "\r\n")]) { $1 }
            }
            (body["from_actor"], body["from_session"]) = (token, "visit-\(token)")
            if route == "offer" { lock.withLock { offer = body; offersByActor[token, default: 0] += 1 } }
            if route == "answer" { lock.withLock { answersByActor[token, default: 0] += 1 } }
            let postKey = "\(route):\(token)"
            let (wait, signal) = AsyncStream<Void>.makeStream()
            var shouldFail = false
            if lock.withLock({
                guard blockPosts.remove(postKey) != nil else { return false }
                postGates[postKey, default: []].append(signal)
                return true
            }) {
                for await _ in wait {}
                shouldFail = lock.withLock { failedPosts.remove(postKey) != nil }
            }
            if shouldFail { throw URLError(.networkConnectionLost) }
            let deliveryKey = "\(route):\(to)"
            let held = lock.withLock { () -> Bool in
                guard holdDeliveries.contains(deliveryKey) else { return false }
                heldDeliveries[deliveryKey, default: []].append(("webrtc.\(route)", body))
                return true
            }
            if !held { lock.withLock { tell[to] }?("webrtc.\(route)", body) }
        }
        return [:]
    }

    func readEvents(origin: URL, roomID: String, token: String, onOpen: @escaping @Sendable () -> Void,
                    onEvent: @escaping @Sendable (String, [String: Any]) -> Void) async throws {
        let (stream, signal) = AsyncStream<Void>.makeStream()
        let (people, initial, drop) = lock.withLock {
            let initial = streams[token] == nil
            visits.append("stream")
            tell[token] = onEvent
            streams[token] = signal
            generation += 1
            let drop = breakFirstStream && !broken
            if drop { broken = true }
            return (here, initial, drop)
        }
        onOpen()
        if drop { return }
        // The server sends a fresh roster on open and repeats the announcement to other participants.
        if crossing {
            var host = person("host")
            host["session_id"] = "new-visit"
            onEvent("room.snapshot", ["peers": [person(token), host]])
        } else if initial || breakFirstStream || snapshotOnReconnect {
            if firstSelfOverride != nil { await waitForSnapshot() }
            let peers = people.map { id -> [String: Any] in
                var entry = person(id)
                if id == token, let override = firstSelfOverride {
                    entry["session_id"] = override.session
                    entry["acl_mode"] = override.acl
                }
                return entry
            }
            onEvent("room.snapshot", ["peers": peers])
        }
        for other in people where other != token { announce(token, to: other) }
        for await _ in stream {}
    }
}

/// A screen in memory that shows something new thirty times a second, or stands still.
private final class MadeUpScreen: ActorSurfaceBufferCaptureBackend, @unchecked Sendable {
    static let width = 1600, height = 1000
    let hidesPasswords = true
    private let lock = NSLock()
    private var isMoving = true, number = 0
    private var pool: CVPixelBufferPool?
    var moves: Bool {
        get { lock.withLock { isMoving } }
        set { lock.withLock { isMoving = newValue } }
    }

    init() {
        let what: [CFString: Any] = [kCVPixelBufferWidthKey: Self.width, kCVPixelBufferHeightKey: Self.height, kCVPixelBufferIOSurfacePropertiesKey: [:],
                                     kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange]
        CVPixelBufferPoolCreate(nil, nil, what as CFDictionary, &pool)
    }

    /// Slanted lines that go on a little each time.
    private func next() -> CVPixelBuffer? {
        var made: CVPixelBuffer?
        guard let pool, CVPixelBufferPoolCreatePixelBuffer(nil, pool, &made) == kCVReturnSuccess, let made else { return nil }
        let n = lock.withLock { () -> Int in
            number += 1
            return number
        }
        CVPixelBufferLockBaseAddress(made, [])
        defer { CVPixelBufferUnlockBaseAddress(made, []) }
        for plane in 0..<2 {
            guard let base = CVPixelBufferGetBaseAddressOfPlane(made, plane) else { return nil }
            let row = CVPixelBufferGetBytesPerRowOfPlane(made, plane)
            for y in 0..<CVPixelBufferGetHeightOfPlane(made, plane) { memset(base + y * row, plane == 0 ? Int32(40 + (y / 8 + n) % 160) : 128, row) }
        }
        return made
    }

    func listWindowCandidates() async -> [ActorSurfaceWindowCandidate] { [] }
    func startWindowBufferStream(actorID: String, candidate: ActorSurfaceWindowCandidate, maxEdgePx: Int, maxFPS: Int,
                                 onBuffer: @escaping @Sendable (CVPixelBuffer, UInt64) -> Void, onEnded: @escaping @Sendable (String) -> Void) async -> ActorSurfaceStreamToken? { nil }

    func startDisplayBufferStream(actorID: String, displayID: CGDirectDisplayID, label: String, maxEdgePx: Int, maxFPS: Int, keepOut: ScreenKeepOutInputs,
                                  onBuffer: @escaping @Sendable (CVPixelBuffer, UInt64) -> Void, onEnded: @escaping @Sendable (String) -> Void) async -> ActorSurfaceStreamToken? {
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "made-up-screen"))
        timer.schedule(deadline: .now(), repeating: 1.0 / 30)
        timer.setEventHandler { [weak self] in
            guard let self, moves, let picture = next() else { return }
            onBuffer(picture, DispatchTime.now().uptimeNanoseconds)
        }
        timer.resume()
        return ActorSurfaceStreamToken { timer.cancel() }
    }
}

/// Counts the pictures a friend gets of one screen, and their size.
private final class Watcher: NSObject, RTCVideoRenderer, @unchecked Sendable {
    private let lock = NSLock()
    private var all: [Int] = []
    func setSize(_ size: CGSize) {}
    func renderFrame(_ frame: RTCVideoFrame?) { if let frame { lock.withLock { all.append(Int(frame.width)) } } }
    var widths: [Int] { lock.withLock { all } }
}

@MainActor private final class Friend {
    let id: String, sender: RoomVideoSender
    private(set) var screens: [String: (RTCVideoTrack, Watcher)] = [:]
    private var said = 0

    init(_ id: String, _ room: MemoryRoom) throws {
        (self.id, sender) = (id, RoomVideoSender(captureBackend: MadeUpScreen(), room: room))
        sender.onScreens = { [weak self] now in
            guard let self else { return }
            for screen in now where screens[screen.surfaceID]?.0.trackId != screen.track.trackId {
                let watcher = Watcher()
                screen.track.add(watcher)
                screens[screen.surfaceID] = (screen.track, watcher)
            }
            screens = screens.filter { id, _ in now.contains { $0.surfaceID == id } }
        }
        sender.join(try RoomFragmentLink.parse("https://room.example/r/room-1#t=\(id)&k=\(key)"), onStopped: { _ in })
    }

    func widths(_ surface: String = "surf-1") -> [Int] { screens[surface]?.1.widths ?? [] }

    /// What a page says when it shows some of the screens small (JOIN-A-ROOM.md, "To save your line").
    func showsSmall(_ surfaces: [String]) throws {
        said += 1
        let plain = try JSONSerialization.data(withJSONObject: ["type": "not_watching", "surfaces": [String](), "small": surfaces])
        let envelope = try RoomDataSeal.seal(plain, keyData: Data(repeating: 1, count: 32), roomID: "room-1", surfaceID: "", actorID: id, seq: said)
        let sealed = try JSONSerialization.jsonObject(with: JSONEncoder().encode(envelope))
        let wire = try JSONSerialization.data(withJSONObject: ["encrypted": true, "envelope": sealed])
        sender.deliverRoomMessage(toActor: nil, fromActor: id, lane: "control", payload: String(decoding: wire, as: UTF8.self))
    }
}

/// 32 bytes of 0x01.
private let key = "AQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQE"

@MainActor private func comes(within seconds: Double = 15, _ what: () -> Bool) async -> Bool {
    let end = Date().addingTimeInterval(seconds)
    while !what() {
        guard Date() < end else { return false }
        try? await Task.sleep(for: .milliseconds(20))
    }
    return true
}

/// A host and their friends over real connections, as on two computers, with only the room's server and the screen made up.
@MainActor @Suite(.serialized) struct RoomCallTests {
    private func host(_ screen: MadeUpScreen, _ room: MemoryRoom) async -> RoomVideoSender {
        let host = RoomVideoSender(captureBackend: screen, room: room)
        let target = RoomVideoSender.Target(signalOrigin: URL(string: "https://room.example")!, roomID: "room-1", surfaceID: "surf-1", actorID: "host",
                                            hostToken: "host", e2eeKey: key, scopeID: "entire_screen", scopeTarget: nil)
        #expect(await host.start(target: target, onStopped: { _ in }))
        return host
    }

    /// WebRTC gives everybody who takes from one source what the slowest of them asks for.
    @Test func oneFriendSeesItInFullAtFullPaceWhileThreeShowItSmall() async throws {
        let room = MemoryRoom(), screen = MadeUpScreen(), host = await host(screen, room)
        let friends = try ["ana", "ben", "cem", "dan"].map { try Friend($0, room) }
        defer { ([host] + friends.map(\.sender)).forEach { $0.stop() } }
        #expect(await comes { friends.allSatisfy { $0.widths().last == MadeUpScreen.width } }, "everybody sees it: \(friends.map { $0.widths().last ?? 0 })")

        for friend in friends.dropFirst() { try friend.showsSmall(["surf-1"]) }
        #expect(await comes { friends.dropFirst().allSatisfy { $0.widths().last == 320 } }, "three have it small: \(friends.map { $0.widths().last ?? 0 })")
        let before = friends.map { $0.widths().count }
        try await Task.sleep(for: .seconds(2))
        let got = zip(friends, before).map { $0.widths().count - $1 }
        #expect(friends[0].widths().last == MadeUpScreen.width && got[0] > 20, "\(got) pictures in two seconds")
        #expect(got.dropFirst().allSatisfy { (3...14).contains($0) && $0 * 2 < got[0] }, "\(got) pictures in two seconds")

        // Nothing moves on it any more, and one of them wants it in full again: they get it at once.
        screen.moves = false
        try await Task.sleep(for: .milliseconds(700))
        try friends[1].showsSmall([])
        #expect(await comes(within: 3) { friends[1].widths().last == MadeUpScreen.width }, "\(friends[1].widths().suffix(5))")
    }

    /// A house without internet for longer than the calls are repeated. "ana" comes before "host", so she is the one who calls.
    @Test func whoeverWasOfflineForLongCallsAgainOnceTheyAreBack() async throws {
        let room = MemoryRoom(), host = await host(MadeUpScreen(), room)
        room.loses("ana")
        let ana = try Friend("ana", room)
        defer { [host, ana.sender].forEach { $0.stop() } }
        #expect(await comes(within: 90) { room.offersLost >= 11 }, "she gave up: \(room.offersLost)")
        try await Task.sleep(for: .seconds(2))
        room.isBack("ana")
        #expect(await comes(within: 10) { !ana.widths().isEmpty }, "she sees it again by herself")
    }

    /// Both have something to send the moment they are connected, so their calls cross and one has to give way.
    @Test func whenBothCallAtTheSameMomentBothAreSeen() async throws {
        for _ in 0..<3 {
            let room = MemoryRoom(), host = await host(MadeUpScreen(), room), ana = try Friend("ana", room)
            defer { [host, ana.sender].forEach { $0.stop() } }
            var hostSees: [String] = []
            host.onScreens = { hostSees = $0.map(\.surfaceID) }
            var hers: String?
            #expect(await comes { !ana.widths().isEmpty || ana.sender.isRunning })
            for _ in 0..<200 where hers == nil {
                hers = await ana.sender.share(scopeID: "entire_screen", scopeTarget: nil, title: "Hers", onEnded: { _ in })
                if hers == nil { try await Task.sleep(for: .milliseconds(5)) }
            }
            let id = try #require(hers)
            #expect(await comes(within: 30) { hostSees.contains(id) && !ana.widths().isEmpty }, "host sees \(hostSees), she got \(ana.widths().count)")
        }
    }

    @Test func oneOfTwoScreensEndsAndTheOtherGoesOn() async throws {
        let room = MemoryRoom(), host = await host(MadeUpScreen(), room), ana = try Friend("ana", room)
        defer { [host, ana.sender].forEach { $0.stop() } }
        #expect(await comes { !ana.widths().isEmpty })
        let second = try #require(await host.share(scopeID: "entire_screen", scopeTarget: nil, title: "Two", onEnded: { _ in }))
        #expect(await comes { !ana.widths(second).isEmpty }, "both are there")
        let watcher = try #require(ana.screens[second]?.1)

        host.stopSharing(second)
        #expect(await comes { ana.screens[second] == nil }, "it is gone for her")
        try await Task.sleep(for: .milliseconds(300))
        let (of1, of2) = (ana.widths().count, watcher.widths.count)
        try await Task.sleep(for: .seconds(1))
        #expect(ana.widths().count > of1 + 8, "the first one goes on")
        #expect(watcher.widths.count == of2, "nothing comes of the second any more")
    }
}

extension RoomCallTests {
    @Test func aReloadDuringJoinCannotRetireTheNewerVisit() async throws {
        let room = MemoryRoom(crossing: true), friend = try Friend("guest", room)
        defer { friend.sender.stop() }
        try #require(await comes { friend.sender.links["host"] != nil })
        room.announce("barrier", to: "guest")
        try #require(await comes { friend.sender.others.people["barrier"] != nil })
        #expect(friend.sender.links["host"]?.session == "new-visit")
        #expect(room.order == ["join", "stream"])
    }

    @Test func aServerRestartRetriesJoinBeforeListening() async throws {
        let room = MemoryRoom(retryJoin: true), friend = try Friend("guest", room)
        defer { friend.sender.stop() }
        try #require(await comes { friend.sender.ready && room.openings > 0 })
        #expect(room.order == ["join", "join", "stream"])
    }

    @Test func aBreakBeforeTheFirstSnapshotReopensOnlyTheStream() async throws {
        let room = MemoryRoom(breakFirstStream: true), friend = try Friend("guest", room)
        defer { friend.sender.stop() }
        try #require(await comes { friend.sender.ready && room.openings == 2 })
        #expect(room.order == ["join", "stream", "stream"])
    }

    @Test func aReplacementSelfSessionStillEnforcesViewOnly() async throws {
        let room = MemoryRoom(), friend = try Friend("guest", room)
        defer { friend.sender.stop() }
        try #require(await comes { friend.sender.mayPoint && friend.sender.ready })
        let me = ["actor_id": "guest", "session_id": "replacement", "acl_mode": "view"]
        room.send("room.snapshot", ["peers": [me]], to: "guest")
        #expect(await comes(within: 1) { !friend.sender.mayPoint })
    }

    @Test func queuedCandidatesSurviveAStreamBreakButOlderVisitsCannotSend() async throws {
        let room = MemoryRoom(), friend = try Friend("guest", room)
        let sender = friend.sender
        defer { sender.stop(); room.resumeRelay() }
        try #require(await comes { sender.ready })
        room.announce("host", to: "guest")
        try #require(await comes { sender.links["host"] != nil && room.lastOffer != nil })
        room.suspendRelay()
        room.send("webrtc.offer", ["from_actor": "host", "from_session": "visit-host"], to: "guest")
        try #require(await comes { room.waitingForRelay })
        room.address(from: "host", to: "guest", session: "visit-host", value: "candidate:kept")
        room.announce("barrier", to: "guest")
        try #require(await comes { sender.others.people["barrier"] != nil })
        room.disconnect("guest")
        try #require(await comes { room.openings == 2 })
        room.resumeRelay()
        try #require(await comes(within: 2) { sender.links["host"]?.pendingIce.count == 1 })
        room.replace("host", for: "guest")
        try #require(await comes { sender.links["host"]?.session == "new-visit" })
        room.address(from: "host", to: "guest", session: "visit-host", value: "candidate:old")
        room.address(from: "host", to: "guest", session: "new-visit", value: "candidate:current")
        #expect(await comes { sender.links["host"]?.pendingIce.map(\.sdp) == ["candidate:current"] })
    }

    @Test func aLateSignedOfferCannotResurrectThePreviousVisit() async throws {
        let room = MemoryRoom(), guest = try Friend("guest", room), host = try Friend("host", room)
        let sender = host.sender
        defer { sender.stop(); guest.sender.stop() }
        try #require(await comes { sender.hasCompany && guest.sender.hasCompany })
        var old = try #require(room.lastOffer)
        let sdp = try #require((old["sdp"] as? [String: String])?["sdp"])
        let message = RoomSdpMessage(roomID: "room-1", fromActor: "guest", toActor: "host",
                                     direction: "offer", kind: "p2p", connID: "late", offerSig: nil, sdp: sdp)
        old["conn_id"] = "late"
        old["sdp_sig"] = try RoomSdpSigner.sdpSignature(message, rootKey: key)
        old["from_actor"] = "guest"
        old["from_session"] = "visit-guest"
        room.replace("guest", for: "host")
        try #require(await comes { sender.links["guest"] == nil })
        let before = room.relayRequests
        room.send("webrtc.offer", old, to: "host")
        room.send("webrtc.offer", ["from_actor": "guest", "from_session": "new-visit"], to: "host")
        try #require(await comes { room.relayRequests >= before + 1 })
        #expect(sender.links["guest"] == nil)
    }

    @Test func lateJoinRefreshesExpiredRelayWithoutHoldingUpLeave() async throws {
        let room = MemoryRoom(ttl: 4), friend = try Friend("guest", room)
        let sender = friend.sender
        defer { sender.stop(); room.resumeRelay() }
        try #require(await comes { sender.ready && room.relayRequests == 1 && sender.relayWaiterCount == 0 })
        room.suspendRelay()
        room.announce("guest2", to: "guest")
        try #require(await comes(within: 1) { sender.links["guest2"] != nil })
        #expect(room.relayRequests == 1)
        try await Task.sleep(for: .milliseconds(2100))
        room.announce("host", to: "guest")
        try #require(await comes(within: 2) { room.waitingForRelay })
        #expect(sender.links["host"] == nil)
        room.leave("host", for: "guest")
        try #require(await comes(within: 1) { sender.others.people["host"] == nil })
        #expect(await comes(within: 1) { sender.relayWaiterCount == 0 })
        room.resumeRelay()
        room.announce("later", to: "guest")
        try #require(await comes { sender.links["later"] != nil })
        #expect(sender.links["host"] == nil)
    }

    @Test func leavingCancelsRelayAndAllWaiters() async throws {
        let room = MemoryRoom(), friend = try Friend("guest", room)
        let sender = friend.sender
        defer { sender.stop(); room.resumeRelay() }
        try #require(await comes { sender.ready && sender.relayWaiterCount == 0 && room.relayRequests > 0 })
        room.announce("caller", to: "guest")
        try #require(await comes(within: 2) { sender.others.people["caller"] != nil })
        room.suspendRelay()
        room.offerTo("guest", from: "caller", session: "visit-caller")
        try #require(await comes(within: 2) { room.waitingForRelay })
        room.announce("host", to: "guest")
        try #require(await comes(within: 2) { sender.relayWaiterCount == 2 })
        sender.stop()
        #expect(sender.relayWaiterCount == 0)
        #expect(await comes(within: 1) { room.cancelledRelays == 1 })
    }

    @Test func sameSessionKeepsItsLinkAndOlderVisitCannotReplaceANewerOne() async throws {
        let room = MemoryRoom(), first = try Friend("guest", room), second = try Friend("host", room)
        let sender = first.sender
        defer { sender.stop(); second.sender.stop() }
        try #require(await comes { sender.hasCompany && second.sender.hasCompany })
        let old = try #require(sender.links["host"])
        room.announce("host", to: "guest")
        room.announce("before", to: "guest")
        try #require(await comes { sender.others.people["before"] != nil })
        #expect(sender.links["host"] === old)
        room.replace("host", for: "guest")
        try #require(await comes { sender.links["host"]?.session == "new-visit" })
        let current = try #require(sender.links["host"])
        room.setConfirmed([["actor_id": "host", "session_id": "new-visit", "joined_at": 2, "is_host": true]])
        room.announce("host", to: "guest")
        room.announce("after", to: "guest")
        try #require(await comes { sender.others.people["after"] != nil })
        #expect(sender.links["host"] === current)
    }

    @Test func newSessionRetiresTheOldTransportBeforeAnyOffer() async throws {
        let room = MemoryRoom(), first = try Friend("host", room), second = try Friend("guest", room)
        let sender = first.sender
        defer { sender.stop(); second.sender.stop() }
        try #require(await comes { sender.hasCompany && second.sender.hasCompany })
        let old = try #require(sender.links["guest"])
        try #require(!old.initiator)
        let (events, sink) = AsyncStream<RoomFrame>.makeStream()
        sender.frameSink = { sink.yield($0) }
        let cursors = sender.others.cursors
        cursors.show(SharedCursor(id: "hand", name: "Guest", whose: "guest", isPerson: true, tip: .zero))
        room.replace("guest", for: "host")
        try #require(await comes(within: 2) { sender.links["guest"] == nil && old.pc.connectionState == .closed })
        sink.finish()
        var departures = 0
        for await frame in events { if case .personLeft = frame { departures += 1 } }
        #expect(departures == 0)
        #expect(cursors.friend("guest") != nil)
    }

    @Test func controlLossIsReportedOnDisconnectAndDepartureAndNeedsANewRequest() async throws {
        let room = MemoryRoom(), host = await host(MadeUpScreen(), room), guest = try Friend("guest", room)
        defer { host.stop(); guest.sender.stop() }
        try #require(await comes { host.links["guest"]?.pc.connectionState == .connected && guest.sender.hasCompany })
        let hostLink = try #require(host.links["guest"])
        let guestLink = try #require(guest.sender.links["host"])
        var losses: [String] = []
        host.onControlPeerLost = { roomID, actorID in losses.append("\(roomID)/\(actorID)") }

        let approval: [String: Any] = ["approved": true, "surface_id": "surf-1"]
        guest.sender.requestControl(on: "surf-1")
        guest.sender.receiveControlState(approval, from: "host")
        #expect(guest.sender.mayControl)

        host.linkStateChanged(hostLink, .disconnected)
        #expect(losses == ["room-1/guest"])
        guest.sender.linkStateChanged(guestLink, .disconnected)
        #expect(!guest.sender.mayControl)

        host.linkStateChanged(hostLink, .connected)
        guest.sender.linkStateChanged(guestLink, .connected)
        guest.sender.receiveControlState(approval, from: "host")
        #expect(!guest.sender.mayControl)
        host.personLeft("guest", session: hostLink.session)
        #expect(losses == ["room-1/guest", "room-1/guest"])
    }

    @Test func failedTransportThenLeaveClearsPresenceAndNotifiesTheRoom() async throws {
        let room = MemoryRoom(), first = try Friend("host", room), second = try Friend("guest", room)
        let sender = first.sender
        defer { sender.stop(); second.sender.stop() }
        try #require(await comes { sender.hasCompany && second.sender.hasCompany })
        let link = try #require(sender.links["guest"])
        let cursors = sender.others.cursors
        cursors.show(SharedCursor(id: "hand", name: "Guest", whose: "guest", isPerson: true, tip: .zero))
        try #require(cursors.friend("guest") != nil)
        let (events, sink) = AsyncStream<RoomFrame>.makeStream()
        sender.frameSink = { sink.yield($0) }
        sender.failedTransport(link)
        try #require(await comes(within: 2) { sender.links["guest"] == nil })
        #expect(sender.others.people["guest"]?.mayPoint == true)
        room.leave("guest", for: "host")
        try #require(await comes { sender.others.people["guest"] == nil })
        #expect(cursors.friend("guest") == nil)
        sink.finish()
        var departures = [RoomFrame]()
        for await frame in events { if case .personLeft = frame { departures.append(frame) } }
        #expect(departures == [.personLeft(roomID: "room-1", actorID: "guest", removed: false)])
    }

    @Test func unknownPeersNeverFetchCredentialsOrOpenLinksAndLegacyNilSessionPeersWork() async throws {
        let room = MemoryRoom(), friend = try Friend("guest", room)
        let sender = friend.sender
        defer { sender.stop(); room.resumeRelay() }
        try #require(await comes { sender.ready && sender.relayWaiterCount == 0 && room.relayRequests > 0 })
        let before = room.relayRequests
        let sampleSdp = "v=0\r\na=fingerprint:sha-256 AA:BB:CC:DD\r\n"
        let sig = try RoomSdpSigner.sdpSignature(
            RoomSdpMessage(roomID: "room-1", fromActor: "stranger", toActor: "guest",
                           direction: "offer", kind: "p2p", connID: "c1", offerSig: nil, sdp: sampleSdp),
            rootKey: key
        )
        room.send("webrtc.offer", [
            "from_actor": "stranger",
            "sdp": ["type": "offer", "sdp": sampleSdp],
            "sdp_sig": sig,
            "conn_id": "c1",
            "conn_kind": "p2p",
        ], to: "guest")
        room.offerTo("guest", from: "absent", session: "visit-absent")
        room.announce("barrier", to: "guest")
        try #require(await comes { sender.others.people["barrier"] != nil })
        #expect(room.relayRequests == before)
        #expect(sender.links["stranger"] == nil)
        #expect(sender.links["absent"] == nil)
        #expect(sender.others.people["stranger"] == nil)

        // A known nil-session legacy peer connects cleanly, and leaving while awaiting credentials aborts reconnect.
        room.announcePeer(["actor_id": "legacy", "display_name": "legacy", "acl_mode": "draw"], to: "guest")
        try #require(await comes(within: 2) { sender.links["legacy"] != nil })
        #expect(sender.links["legacy"]?.session == nil)

        room.suspendRelay()
        room.announcePeer(["actor_id": "legacy2", "display_name": "legacy2", "acl_mode": "draw"], to: "guest")
        try #require(await comes(within: 2) { room.waitingForRelay })
        room.leave("legacy2", session: nil, for: "guest")
        try #require(await comes(within: 1) { sender.relayWaiterCount == 0 && sender.others.people["legacy2"] == nil })
        room.resumeRelay()
        room.announce("after-legacy", to: "guest")
        try #require(await comes { sender.others.people["after-legacy"] != nil })
        #expect(sender.links["legacy2"] == nil)
    }

    @Test func departureDuringConnectedMediaCancelsQueuedWorkEarlyIceAndRetries() async throws {
        let room = MemoryRoom(), first = try Friend("guest", room), second = try Friend("host", room)
        let sender = first.sender
        defer { sender.stop(); second.sender.stop(); room.resumeRelay() }
        try #require(await comes { sender.links["host"]?.pc.connectionState == .connected && second.sender.hasCompany })
        let link = try #require(sender.links["host"])
        let (events, sink) = AsyncStream<RoomFrame>.makeStream()
        sender.frameSink = { sink.yield($0) }

        room.suspendRelay()
        room.send("webrtc.offer", ["from_actor": "host", "from_session": "visit-host"], to: "guest")
        try #require(await comes(within: 2) { room.waitingForRelay && sender.relayWaiterCount == 1 })
        room.address(from: "host", to: "guest", session: "visit-host", value: "candidate:before-leave")
        room.leave("host", for: "guest")
        try #require(await comes(within: 2) { sender.relayWaiterCount == 0 })
        // Direct media link stays open while still connected, but queued work and watches are cancelled.
        #expect(sender.links["host"] === link)
        #expect(link.offerWatch == nil)
        room.resumeRelay()
        let beforeOffers = room.offerCount(from: "guest")
        room.address(from: "host", to: "guest", session: "visit-host", value: "candidate:stale")
        room.announce("barrier", to: "guest")
        try #require(await comes { sender.others.people["barrier"] != nil })
        #expect(link.pendingIce.isEmpty)
        #expect(room.offerCount(from: "guest") == beforeOffers)

        sender.linkStateChanged(link, .disconnected)
        try #require(await comes(within: 2) { sender.links["host"] == nil && sender.others.people["host"] == nil })
        sink.finish()
        var departures = [RoomFrame]()
        for await frame in events { if case .personLeft = frame { departures.append(frame) } }
        #expect(departures == [.personLeft(roomID: "room-1", actorID: "host", removed: false)])
    }

    @Test func aLegacyPeerIsStillPresentAfterTransportFailureUntilTheNextSnapshot() async throws {
        let room = MemoryRoom(), viewer = try Friend("guest", room)
        let sender = viewer.sender
        defer { sender.stop() }
        try #require(await comes { sender.ready })
        room.announcePeer(["actor_id": "legacy", "acl_mode": "draw"], to: "guest")
        try #require(await comes { sender.links["legacy"] != nil })
        let link = try #require(sender.links["legacy"])
        let cursors = sender.others.cursors
        cursors.show(SharedCursor(id: "hand", name: "Guest", whose: "legacy", isPerson: true, tip: .zero))
        sender.failedTransport(link)
        #expect(sender.others.people["legacy"] != nil)
        #expect(cursors.friend("legacy") != nil)
        room.snapshot("guest", peers: ["guest"])
        try #require(await comes { sender.others.people["legacy"] == nil && cursors.friend("legacy") == nil })
    }

    @Test func stopClearsHostRosterToo() async throws {
        let room = MemoryRoom(), hostSender = await host(MadeUpScreen(), room), guest = try Friend("guest", room)
        defer { hostSender.stop(); guest.sender.stop() }
        try #require(await comes { hostSender.hasCompany && hostSender.others.people["guest"] != nil })
        hostSender.stop()
        #expect(hostSender.others.people.isEmpty)
        #expect(!hostSender.ready)
        #expect(hostSender.links.values.isEmpty)
    }

    @Test func freshAuthoritativeSnapshotWithNewLocalSessionEnablesShareWithSnapshotAcl() async throws {
        let drawRoom = MemoryRoom(joinAcl: "view", firstSelfOverride: (session: "adopted-draw", acl: "draw"))
        let drawGuest = try Friend("guest", drawRoom)
        defer { drawGuest.sender.stop() }
        try #require(await comes(within: 2) { drawGuest.sender.ready && drawGuest.sender.mayPoint })
        let shared = await drawGuest.sender.share(scopeID: "entire_screen", scopeTarget: nil, title: "Adopted", onEnded: { _ in })
        #expect(shared != nil)

        let viewRoom = MemoryRoom(joinAcl: "draw", firstSelfOverride: (session: "adopted-view", acl: "view"))
        viewRoom.suspendSnapshot()
        let viewGuest = try Friend("guest", viewRoom)
        defer { viewRoom.resumeSnapshot(); viewGuest.sender.stop() }
        try #require(await comes { viewRoom.waitingForSnapshot })
        #expect(!viewGuest.sender.ready)
        viewRoom.resumeSnapshot()
        try #require(await comes(within: 2) { viewGuest.sender.ready && !viewGuest.sender.mayPoint })
        let blocked = await viewGuest.sender.share(scopeID: "entire_screen", scopeTarget: nil, title: "Blocked", onEnded: { _ in })
        #expect(blocked == nil)
    }

    @Test func joinedAtRejectsOlderDifferentSessionAnnouncementWithoutPermanentLockoutOnClockRegression() async throws {
        let room = MemoryRoom(), friend = try Friend("guest", room)
        let sender = friend.sender
        defer { sender.stop() }
        try #require(await comes { sender.ready })

        room.announcePeer(["actor_id": "host", "session_id": "s2", "joined_at": 200, "acl_mode": "draw", "is_host": true], to: "guest")
        try #require(await comes(within: 2) { sender.links["host"]?.session == "s2" })
        let activeLink = try #require(sender.links["host"])

        room.setConfirmed([["actor_id": "host", "session_id": "s2", "joined_at": 200, "is_host": true]])
        // Same session with an earlier timestamp is still treated as repeated.
        room.announcePeer(["actor_id": "host", "session_id": "s2", "joined_at": 100, "acl_mode": "draw", "is_host": true], to: "guest")
        // Different session with an earlier joined_at does not supersede the active peer on announcement.
        room.announcePeer(["actor_id": "host", "session_id": "s1", "joined_at": 100, "acl_mode": "draw", "is_host": true], to: "guest")
        room.announce("barrier", to: "guest")
        try #require(await comes { sender.others.people["barrier"] != nil })
        #expect(sender.links["host"] === activeLink)
        #expect(sender.links["host"]?.session == "s2")

        // The stream can be stale too. A fresh read decides whether the clock moved back.
        room.setConfirmed([["actor_id": "host", "session_id": "s3", "joined_at": 150, "acl_mode": "draw", "is_host": true]])
        room.snapshotPeers([
            ["actor_id": "guest", "session_id": "visit-guest", "acl_mode": "draw"],
            ["actor_id": "host", "session_id": "s3", "joined_at": 150, "acl_mode": "draw", "is_host": true],
        ], to: "guest")
        try #require(await comes(within: 2) { sender.links["host"]?.session == "s3" })

        // Departure followed by a regressed-clock join also reconnects cleanly.
        room.leave("host", session: "s3", for: "guest")
        try #require(await comes(within: 2) { sender.links["host"] == nil })
        room.announcePeer(["actor_id": "host", "session_id": "s4", "joined_at": 50, "acl_mode": "draw", "is_host": true], to: "guest")
        #expect(await comes(within: 2) { sender.links["host"]?.session == "s4" })
    }

    @Test func unansweredLocalChangesResumeNegotiationOnReturnForBothSides() async throws {
        let room = MemoryRoom(), hostSender = await host(MadeUpScreen(), room), guest = try Friend("guest", room)
        defer { hostSender.stop(); guest.sender.stop() }
        try #require(await comes { !guest.widths().isEmpty })
        let hostLink = try #require(hostSender.links["guest"])
        try #require(!hostLink.initiator)

        // Noninitiator ("host") shares a second screen while "guest" is departed, then resumes on return.
        room.leave("guest", for: "host")
        try await Task.sleep(for: .milliseconds(100))
        let hostOffersBefore = room.offerCount(from: "host")
        let second = try #require(await hostSender.share(scopeID: "entire_screen", scopeTarget: nil, title: "Two", onEnded: { _ in }))
        try await Task.sleep(for: .milliseconds(250))
        #expect(room.offerCount(from: "host") == hostOffersBefore)
        #expect(guest.screens[second] == nil)

        room.announce("guest", to: "host")
        #expect(await comes(within: 10) { !guest.widths(second).isEmpty })

        // Noninitiator stops that screen right before departure (offer sent and unanswered), then resumes on return.
        room.loses("host")
        hostSender.stopSharing(second)
        try #require(await comes(within: 2) { hostLink.pc.signalingState == .haveLocalOffer && hostLink.offerWatch != nil })
        room.leave("guest", for: "host")
        try #require(await comes(within: 2) { hostLink.offerWatch == nil })
        room.restores("host")
        let hostOffersBeforeReturn = room.offerCount(from: "host")
        try await Task.sleep(for: .milliseconds(250))
        #expect(room.offerCount(from: "host") == hostOffersBeforeReturn)

        room.announce("guest", to: "host")
        #expect(await comes(within: 10) { guest.screens[second] == nil })

        // Initiator ("guest") shares a screen while "host" is departed, then resumes on return.
        var hostSees: [String] = []
        hostSender.onScreens = { hostSees = $0.map(\.surfaceID) }
        room.leave("host", for: "guest")
        try await Task.sleep(for: .milliseconds(100))
        let guestOffersBefore = room.offerCount(from: "guest")
        let guestScreen = try #require(await guest.sender.share(scopeID: "entire_screen", scopeTarget: nil, title: "Guest screen", onEnded: { _ in }))
        try await Task.sleep(for: .milliseconds(250))
        #expect(room.offerCount(from: "guest") == guestOffersBefore)
        #expect(!hostSees.contains(guestScreen))

        room.announce("host", to: "guest")
        #expect(await comes(within: 10) { hostSees.contains(guestScreen) })
    }
}

extension RoomCallTests {
    @Test func temporaryDepartureMidOfferFinishesNegotiationWithoutPostingAndRecoversOnReturn() async throws {
        let room = MemoryRoom(), hostSender = await host(MadeUpScreen(), room), guest = try Friend("guest", room)
        defer { hostSender.stop(); guest.sender.stop() }
        try #require(await comes { !guest.widths().isEmpty })
        let guestLink = try #require(guest.sender.links["host"])
        try #require(guestLink.pc.connectionState == .connected)

        room.holdDelivery("offer", to: "guest")
        let second = try #require(await hostSender.share(scopeID: "entire_screen", scopeTarget: nil, title: "Two", onEnded: { _ in }))
        try #require(await comes(within: 5) { room.hasHeldDelivery("offer", to: "guest") })

        let answersBefore = room.answerCount(from: "guest")
        guestLink.pendingIce = (0..<8).map {
            RTCIceCandidate(sdp: "candidate:\($0) 1 UDP 1 127.0.0.1 9 typ host", sdpMLineIndex: 0, sdpMid: "0")
        }
        room.releaseDelivery("offer", to: "guest")
        let answerDeadline = Date().addingTimeInterval(2)
        while !guestLink.answering && Date() < answerDeadline { await Task.yield() }
        try #require(guestLink.answering)
        // Deliver the event synchronously on the sender's actor, before WebRTC resumes.
        guest.sender.personLeft("host", session: "visit-host")
        try #require(await comes(within: 2) { !guestLink.answering })

        #expect(guest.sender.links["host"] === guestLink)
        #expect(guestLink.pc.signalingState == .stable)
        #expect(room.answerCount(from: "guest") == answersBefore)

        // New signals from the departed peer are refused while absent.
        let relaysBefore = room.relayRequests
        room.offerTo("guest", from: "host", session: "visit-host")
        room.announce("barrier", to: "guest")
        try #require(await comes { guest.sender.others.people["barrier"] != nil })
        #expect(room.relayRequests == relaysBefore)
        #expect(room.answerCount(from: "guest") == answersBefore)

        // Returning on the same session recovers cleanly when the peer retries its offer.
        room.announce("host", to: "guest")
        room.announce("guest", to: "host")
        #expect(await comes(within: 10) { !guest.widths(second).isEmpty })
    }

    @Test func temporaryDepartureMidAnswerStillVerifiesRetainedLinkWithoutBypassingRemoval() async throws {
        let room = MemoryRoom(), guest = try Friend("guest", room), peer = try Friend("peer", room)
        defer { guest.sender.stop(); peer.sender.stop() }
        try #require(await comes(within: 10) {
            peer.sender.links["guest"]?.pc.connectionState == .connected &&
            guest.sender.links["peer"]?.pc.connectionState == .connected
        })
        let peerLink = try #require(peer.sender.links["guest"])
        try #require(!peerLink.verified)

        room.holdDelivery("answer", to: "peer")
        let shared = try #require(await peer.sender.share(scopeID: "entire_screen", scopeTarget: nil, title: "Peer", onEnded: { _ in }))
        try #require(await comes(within: 5) { room.hasHeldDelivery("answer", to: "peer") && peerLink.pc.signalingState == .haveLocalOffer })

        peerLink.pendingIce = (0..<12).map {
            RTCIceCandidate(sdp: "candidate:\($0) 1 UDP 1 127.0.0.1 9 typ host", sdpMLineIndex: 0, sdpMid: "0")
        }
        room.releaseDelivery("answer", to: "peer")
        let stableDeadline = Date().addingTimeInterval(2)
        while peerLink.pc.signalingState != .stable && Date() < stableDeadline { await Task.yield() }
        try #require(peerLink.pc.signalingState == .stable)
        try #require(!peerLink.verified)
        peer.sender.personLeft("guest", session: "visit-guest")
        #expect(await comes(within: 2) { peerLink.verified })
        #expect(peer.sender.links["guest"] === peerLink)
        #expect(await comes(within: 5) { !guest.widths(shared).isEmpty })

        // Removal still closes the retained link immediately and refuses the peer.
        room.send("acl.updated", ["actor_id": "guest", "revoked": true], to: "peer")
        #expect(await comes(within: 2) { peer.sender.links["guest"] == nil && peer.sender.refused.contains("guest") })
    }

    @Test func clockRegressionConfirmationSurvivesOldLeaveAclEditAndRepeatedVisit() async throws {
        let room = MemoryRoom(), friend = try Friend("guest", room)
        let sender = friend.sender
        defer { sender.stop(); room.resumeSnapshot(); room.resumeRelay() }
        try #require(await comes { sender.ready })

        room.announcePeer(["actor_id": "host", "session_id": "s2", "joined_at": 200, "acl_mode": "draw", "is_host": true], to: "guest")
        try #require(await comes(within: 2) { sender.links["host"]?.session == "s2" })

        room.suspendSnapshot()
        room.setConfirmed([["actor_id": "host", "session_id": "s3", "joined_at": 150, "acl_mode": "draw", "is_host": true]])
        room.announcePeer(["actor_id": "host", "session_id": "s3", "joined_at": 150, "acl_mode": "draw", "is_host": true], to: "guest")
        try #require(await comes(within: 2) { room.waitingForSnapshot })

        // Queued work for the old session is still cancelled when the old peer leaves.
        room.suspendRelay()
        room.offerTo("guest", from: "host", session: "s2")
        try #require(await comes(within: 2) { room.waitingForRelay })

        room.restrictToWatching("host", for: "guest")
        room.announcePeer(["actor_id": "host", "session_id": "s2", "joined_at": 200, "acl_mode": "draw", "is_host": true], to: "guest")
        room.leave("host", session: "s2", for: "guest")
        try #require(await comes(within: 2) { sender.relayWaiterCount == 0 })
        room.resumeRelay()

        room.resumeSnapshot()
        #expect(await comes(within: 2) { sender.links["host"]?.session == "s3" })
    }

    @Test func clockRegressionAdoptsFreshThirdVisitAndStaleReplyCannotOverrideNewerAnnounce() async throws {
        let room = MemoryRoom(), friend = try Friend("guest", room)
        let sender = friend.sender
        defer { sender.stop(); room.resumeSnapshot() }
        try #require(await comes { sender.ready })

        room.announcePeer(["actor_id": "host", "session_id": "s2", "joined_at": 200, "acl_mode": "draw", "is_host": true], to: "guest")
        try #require(await comes(within: 2) { sender.links["host"]?.session == "s2" })

        // Authoritative snapshot already holds a fresh third visit (s4): adopt s4 rather than dropping it.
        room.suspendSnapshot()
        room.setConfirmed([["actor_id": "host", "session_id": "s4", "joined_at": 160, "acl_mode": "draw", "is_host": true]])
        room.announcePeer(["actor_id": "host", "session_id": "s3", "joined_at": 150, "acl_mode": "draw", "is_host": true], to: "guest")
        try #require(await comes(within: 2) { room.waitingForSnapshot })
        room.resumeSnapshot()
        try #require(await comes(within: 2) { sender.links["host"]?.session == "s4" })

        // A stale confirmation reply returning after a newer announcement must not override the newer visit.
        room.suspendSnapshot()
        room.setConfirmed([["actor_id": "host", "session_id": "s5", "joined_at": 140, "acl_mode": "draw", "is_host": true]])
        room.announcePeer(["actor_id": "host", "session_id": "s5", "joined_at": 140, "acl_mode": "draw", "is_host": true], to: "guest")
        try #require(await comes(within: 2) { room.waitingForSnapshot })
        room.announcePeer(["actor_id": "host", "session_id": "s6", "joined_at": 500, "acl_mode": "draw", "is_host": true], to: "guest")
        try #require(await comes(within: 2) { sender.links["host"]?.session == "s6" })
        room.resumeSnapshot()
        room.announce("barrier", to: "guest")
        try #require(await comes { sender.others.people["barrier"] != nil })
        #expect(sender.links["host"]?.session == "s6")
    }

    @Test func aNewSelfVisitUpdatesPermissionsWithoutClosingRetainedMedia() async throws {
        let room = MemoryRoom(), guest = try Friend("guest", room), hostFriend = try Friend("host", room)
        defer { guest.sender.stop(); hostFriend.sender.stop() }
        try #require(await comes { guest.sender.links["host"]?.pc.connectionState == .connected })
        let link = try #require(guest.sender.links["host"])
        let me = ["actor_id": "guest", "session_id": "new", "acl_mode": "view"]
        room.leave("host", for: "guest")
        room.announcePeer(me, to: "guest")
        room.snapshotPeers([me], to: "guest")
        try #require(await comes { !guest.sender.mayPoint })
        #expect(guest.sender.links["host"] === link)
        #expect(link.pc.connectionState == .connected)
        guest.sender.linkStateChanged(link, .disconnected)
        #expect(guest.sender.others.people["host"] == nil)
    }

    @Test func confirmationWithoutThePeerAppliesDeparture() async throws {
        let room = MemoryRoom(), listener = try Friend("host", room)
        defer { listener.sender.stop() }
        try #require(await comes { listener.sender.ready })
        room.announce("guest", to: "host")
        try #require(await comes { listener.sender.others.people["guest"] != nil })
        room.setConfirmed([])
        room.announcePeer(["actor_id": "guest", "session_id": "earlier", "joined_at": 0], to: "host")
        #expect(await comes(within: 2) { listener.sender.others.people["guest"] == nil })
    }

    @Test func offerDuringVisitCheckSurvivesDirectAnnouncementOrSnapshot() async throws {
        for direct in [true, false] {
            let room = MemoryRoom(), listener = try Friend("host", room)
            defer { listener.sender.stop(); room.resumeSnapshot() }
            try #require(await comes { listener.sender.ready })
            room.announcePeer(["actor_id": "guest", "session_id": "old", "joined_at": 10], to: "host")
            try #require(await comes { listener.sender.others.people["guest"] != nil })
            room.suspendSnapshot()
            // The guest's real first offer must arrive before either confirmation.
            room.holdDelivery("offer", to: "host")
            let caller = try Friend("guest", room)
            defer { caller.sender.stop() }
            try #require(await comes { room.waitingForSnapshot && room.hasHeldDelivery("offer", to: "host") })
            room.releaseDelivery("offer", to: "host")
            room.announce("barrier", to: "host")
            try #require(await comes { listener.sender.others.people["barrier"] != nil })
            #expect(listener.sender.links["guest"] == nil)
            #expect(room.answerCount(from: "host") == 0)
            let fresh: [String: Any] = ["actor_id": "guest", "session_id": "visit-guest", "joined_at": 11, "acl_mode": "draw"]
            if direct {
                room.announcePeer(fresh, to: "host")
            } else {
                room.setConfirmed([fresh])
                room.resumeSnapshot()
            }
            #expect(await comes(within: 2) { room.answerCount(from: "host") == 1 })
            #expect(listener.sender.links["guest"]?.session == "visit-guest")
            #expect(room.offerCount(from: "guest") == 1)
        }
    }

    @Test func retainedConnectedLinkKeepsJoinedAtAndRejectsOlderSessionAfterLeave() async throws {
        let room = MemoryRoom(initialJoinedAt: 200), guest = try Friend("guest", room), hostFriend = try Friend("host", room)
        defer { guest.sender.stop(); hostFriend.sender.stop() }
        try #require(await comes { guest.sender.links["host"]?.pc.connectionState == .connected })
        let liveLink = try #require(guest.sender.links["host"])

        room.leave("host", for: "guest")
        try #require(await comes(within: 2) { liveLink.offerWatch == nil })
        #expect(guest.sender.links["host"] === liveLink)

        // A delayed older-session announcement must not tear down the retained connected link.
        room.setConfirmed([])
        room.announcePeer(["actor_id": "host", "session_id": "older-visit", "joined_at": 100, "acl_mode": "draw", "is_host": true], to: "guest")
        room.announce("barrier", to: "guest")
        try #require(await comes { guest.sender.others.people["barrier"] != nil })
        #expect(guest.sender.links["host"] === liveLink)
        #expect(liveLink.session == "visit-host")
        #expect(liveLink.pc.connectionState == .connected)
    }

    @Test func equalOrMissingJoinedAtRequiresConfirmationBeforeReplacingActiveVisit() async throws {
        let room = MemoryRoom(), friend = try Friend("guest", room)
        let sender = friend.sender
        defer { sender.stop() }
        try #require(await comes { sender.ready })

        room.announcePeer(["actor_id": "host", "session_id": "s2", "joined_at": 200, "acl_mode": "draw", "is_host": true], to: "guest")
        try #require(await comes(within: 2) { sender.links["host"]?.session == "s2" })
        let activeLink = try #require(sender.links["host"])

        room.setConfirmed([["actor_id": "host", "session_id": "s2", "joined_at": 200, "is_host": true]])
        room.announcePeer(["actor_id": "host", "session_id": "s-equal", "joined_at": 200, "acl_mode": "draw", "is_host": true], to: "guest")
        room.announcePeer(["actor_id": "host", "session_id": "s-missing", "acl_mode": "draw", "is_host": true], to: "guest")
        room.announce("barrier", to: "guest")
        try #require(await comes { sender.others.people["barrier"] != nil })
        #expect(sender.links["host"] === activeLink)
        #expect(sender.links["host"]?.session == "s2")

        // Equal joined_at is adopted once confirmed by the authoritative snapshot.
        room.setConfirmed([["actor_id": "host", "session_id": "s3", "joined_at": 200, "acl_mode": "draw", "is_host": true]])
        room.announcePeer(["actor_id": "host", "session_id": "s3", "joined_at": 200, "acl_mode": "draw", "is_host": true], to: "guest")
        #expect(await comes(within: 2) { sender.links["host"]?.session == "s3" })
    }

    @Test func politeCollisionRenegotiatesLocalChangesWhileSupersededPostIsDelayed() async throws {
        let room = MemoryRoom(), hostSender = await host(MadeUpScreen(), room), guest = try Friend("guest", room)
        defer { hostSender.stop(); guest.sender.stop(); room.resumePost("offer", from: "host") }
        try #require(await comes { !guest.widths().isEmpty })
        var hostSees: [String] = []
        hostSender.onScreens = { hostSees = $0.map(\.surfaceID) }

        room.suspendPost("offer", from: "host")
        let second = try #require(await hostSender.share(scopeID: "entire_screen", scopeTarget: nil, title: "Two", onEnded: { _ in }))
        try #require(await comes(within: 2) { room.waitingForPost("offer", from: "host") })
        let hostOffersAtCollision = room.offerCount(from: "host")
        room.holdDelivery("answer", to: "host")

        let guestScreen = try #require(await guest.sender.share(scopeID: "entire_screen", scopeTarget: nil, title: "Guest", onEnded: { _ in }))
        try #require(await comes(within: 5) { hostSees.contains(guestScreen) })

        try #require(await comes {
            room.offerCount(from: "host") > hostOffersAtCollision && room.hasHeldDelivery("answer", to: "host")
        })
        // The replacement is awaiting its answer. A late failure of the first
        // POST must not switch the replacement's 6 s watch to a 1.5 s retry.
        let count = room.offerCount(from: "host")
        room.resumePost("offer", from: "host", fail: true)
        try await Task.sleep(for: .seconds(2))
        #expect(room.offerCount(from: "host") == count)
        room.releaseDelivery("answer", to: "host")
        #expect(await comes { !guest.widths(second).isEmpty })
    }

    @Test func eventsYieldedRightBeforeStreamEofAreNotDropped() async throws {
        let room = MemoryRoom(), guest = try Friend("guest", room)
        defer { guest.sender.stop() }
        try #require(await comes { guest.sender.ready && guest.sender.mayPoint })
        room.announce("other", to: "guest")
        try #require(await comes { guest.sender.others.people["other"] != nil })

        room.sendAndDisconnect("acl.updated", ["actor_id": "guest", "acl_mode": "view"], to: "guest")
        #expect(await comes(within: 1) { !guest.sender.mayPoint })
        try #require(await comes(within: 2) { room.openings == 2 })
        room.sendAndDisconnect("peer.left", ["actor_id": "other", "session_id": "visit-other"], to: "guest")
        #expect(await comes(within: 1) { guest.sender.others.people["other"] == nil })
    }

    @Test func iceRestartDuringSlowOfferPostStillRenegotiatesAfterAnswer() async throws {
        let room = MemoryRoom(), hostSender = await host(MadeUpScreen(), room), guest = try Friend("guest", room)
        defer { hostSender.stop(); guest.sender.stop(); room.resumePost("offer", from: "guest") }
        try #require(await comes { !guest.widths().isEmpty })
        let guestLink = try #require(guest.sender.links["host"])

        room.suspendPost("offer", from: "guest")
        _ = try #require(await guest.sender.share(scopeID: "entire_screen", scopeTarget: nil, title: "Guest", onEnded: { _ in }))
        try #require(await comes(within: 2) { room.waitingForPost("offer", from: "guest") })
        let offersBeforeResume = room.offerCount(from: "guest")

        guestLink.pc.restartIce()
        guest.sender.linkNeedsOffer(guestLink)
        #expect(guestLink.needsNegotiation)
        room.resumePost("offer", from: "guest")

        #expect(await comes(within: 5) { room.offerCount(from: "guest") >= offersBeforeResume + 1 })
    }

    @Test func reannouncingStalledConnectionSendsSingleIceRestartOffer() async throws {
        let room = MemoryRoom(dropIce: true), guest = try Friend("guest", room), hostFriend = try Friend("host", room)
        defer { guest.sender.stop(); hostFriend.sender.stop() }
        try #require(await comes(within: 5) {
            guest.sender.links["host"]?.pc.signalingState == .stable &&
            guest.sender.links["host"]?.checked == true
        })
        let guestLink = try #require(guest.sender.links["host"])
        try #require(guestLink.pc.connectionState != .connected)

        // Wait past the 5s openedAt threshold so announce chooses .restartIce on a stable, non-connected link.
        try await Task.sleep(for: .milliseconds(5200))
        room.holdDelivery("answer", to: "guest")
        let before = room.offerCount(from: "guest")
        room.announce("host", to: "guest")
        try #require(await comes(within: 2) { room.offerCount(from: "guest") >= before + 1 && room.hasHeldDelivery("answer", to: "guest") })

        // Wait past the old 300ms double-offer window: only one ICE-restart offer must have been sent.
        try await Task.sleep(for: .milliseconds(700))
        #expect(room.offerCount(from: "guest") == before + 1)

        // Previous retries cannot exhaust the next change's retry budget.
        guestLink.offerTries = 10
        room.releaseDelivery("answer", to: "guest")
        try #require(await comes(within: 2) { guestLink.pc.signalingState == .stable && guestLink.offerSig == nil })
        #expect(guestLink.offerTries == 0)
    }
}

/// A tone that never goes to an output device. Both WebRTC peers and the real room's signing
/// and permission checks run, while the two ends that would touch the hardware stay silent.
@MainActor private final class SilentComputer: ComputerAudioCapturing {
    var emit: (@Sendable (Data) -> Void)?
    var end: (@Sendable () -> Void)?
    var stopped = false
    var pause: CheckedContinuation<Void, Never>?
    var wait = false
    var hasConsent = true
    var refusal: MacCaptureError?
    func start(samples: @escaping @Sendable (Data) -> Void, ended: @escaping @Sendable () -> Void) async throws {
        if let refusal { throw refusal }
        (emit, end) = (samples, ended)
        if wait { await withCheckedContinuation { pause = $0 } }
    }
    var holdStop = false
    var finishStop: (@MainActor (Bool) -> Void)?
    func stop(reportDelay: @escaping @MainActor (Bool) -> Void) {
        stopped = true
        finishStop = reportDelay
        if !holdStop { reportDelay(false) }
    }
}

extension ComputerAudioCaptureTests {
    @Test func computerSoundCrossesARealRoomWithoutTurningOnTheMic() async throws {
        let room = MemoryRoom(), first = try Friend("host", room), other = try Friend("guest", room)
        let a = first.sender, b = other.sender
        defer { a.stop(); b.stop() }
        let source = SilentComputer()
        a.makeComputerAudio = { _ in source }
        let frame = PCMChunker.littleEndian((0..<480).map { Int16(5000 * sin(Double($0) / 10)) })
        var received: [Data] = []
        b.receiveComputerAudio = { who, pcm in
            #expect(who == "host")
            received.append(pcm)
        }
        #expect(await comes { a.hasCompany && b.hasCompany })
        #expect(a.computerSound == .off && !a.isTalking)
        await a.startComputerAudio()
        #expect(await comes { a.computerSound == .sharing && !a.isTalking })
        #expect(await comes {
            if !received.isEmpty { return true }
            source.emit?(frame)
            return false
        })
        #expect(received.first == frame)
        #expect(!b.isTalking && b.computerSound == .off)
        a.stopComputerAudio()
        #expect(source.stopped && a.computerSound == .off)
        try await Task.sleep(for: .milliseconds(150))
        let count = received.count
        source.emit?(frame)
        try await Task.sleep(for: .milliseconds(150))
        #expect(received.count == count)
        #expect(a.isRunning && b.isRunning)
    }

    @Test func stoppingTheLastScreenStopsSoundButKeepsTheRoomOpen() async throws {
        let room = MemoryRoom(), friend = try Friend("guest", room)
        let sender = friend.sender, source = SilentComputer()
        defer { sender.stop() }
        sender.makeComputerAudio = { _ in source }
        #expect(await comes { sender.ready })
        let screen = try #require(await sender.share(scopeID: "entire_screen", scopeTarget: nil,
                                                     title: "Screen", onEnded: { _ in }))
        await sender.startComputerAudio()
        #expect(sender.computerSound.active && !source.stopped)
        sender.stopSharing(screen)
        #expect(source.stopped && sender.computerSound == .off && sender.isRunning)
        source.end?()
        await Task.yield()
        #expect(sender.computerSound == .off)
    }

    @Test func closingTheRoomStopsComputerSound() async throws {
        let room = MemoryRoom(), friend = try Friend("guest", room)
        let sender = friend.sender, source = SilentComputer()
        defer { sender.stop() }
        sender.makeComputerAudio = { _ in source }
        #expect(await comes { sender.ready })
        await sender.startComputerAudio()
        #expect(sender.computerSound.active && !source.stopped)
        room.closeRoom()
        #expect(await comes { source.stopped && sender.computerSound == .off && !sender.isRunning })
        source.emit?(Data(repeating: 0, count: 960))
        await Task.yield()
        #expect(sender.computerSound == .off && !sender.isTalking)
    }

    @Test func losingPermissionEndsAnActiveShareAndBlocksRestart() async throws {
        let room = MemoryRoom(), friend = try Friend("guest", room)
        let sender = friend.sender, source = SilentComputer()
        defer { sender.stop() }
        sender.makeComputerAudio = { _ in source }
        #expect(await comes { sender.ready })
        await sender.startComputerAudio()
        #expect(sender.computerSound == .waiting)
        room.restrictToWatching("guest")
        #expect(await comes { source.stopped && sender.computerSound == .off })
        await sender.startComputerAudio()
        #expect(sender.computerSound == .denied && !sender.isTalking)
    }

    @Test func macOSRefusalOffersSettingsWithoutTurningOnTheMic() async throws {
        let room = MemoryRoom(), friend = try Friend("host", room)
        let sender = friend.sender, source = SilentComputer()
        defer { sender.stop() }
        source.refusal = .permissionDenied
        sender.makeComputerAudio = { _ in source }
        #expect(await comes { sender.ready })
        await sender.startComputerAudio()
        #expect(sender.computerSound == .permissionDenied && source.stopped && !sender.isTalking)
        source.refusal = .consentRequired
        await sender.startComputerAudio()
        #expect(sender.computerSound == .denied && !sender.isTalking)
        source.refusal = nil
        await sender.startComputerAudio()
        #expect(sender.computerSound == .waiting && !sender.isTalking)
    }

    @Test func revokedConsentStopsEvenWhenASampleWasAlreadyQueued() async throws {
        let room = MemoryRoom(), friend = try Friend("host", room)
        let sender = friend.sender, source = SilentComputer()
        defer { sender.stop() }
        sender.makeComputerAudio = { _ in source }
        try #require(await comes { sender.ready })
        await sender.startComputerAudio()
        try #require(sender.computerSound == .waiting)
        source.emit?(Data(repeating: 1, count: 960))
        source.hasConsent = false
        #expect(await comes { source.stopped && sender.computerSound == .denied })
    }

    @Test func aLatePermissionOrErrorCannotRestartSound() async throws {
        let room = MemoryRoom(), friend = try Friend("host", room)
        let sender = friend.sender
        defer { sender.stop() }
        #expect(await comes { sender.ready })
        let first = SilentComputer()
        first.wait = true
        sender.makeComputerAudio = { _ in first }
        let opening = Task { await sender.startComputerAudio() }
        #expect(await comes { first.pause != nil })
        sender.stopComputerAudio()
        first.pause?.resume()
        await opening.value
        #expect(first.stopped && sender.computerSound == .off)
        let next = SilentComputer()
        sender.makeComputerAudio = { _ in next }
        await sender.startComputerAudio()
        first.end?()
        #expect(sender.computerSound == .waiting)
        next.end?()
        #expect(await comes { sender.computerSound == .failed && next.stopped })
        sender.stop()
        #expect(sender.computerSound == .off)
    }
}

extension ComputerAudioCaptureTests {
    @Test func lostSignalingPausesAudioUntilCurrentMembershipIsConfirmed() async throws {
        let room = MemoryRoom(), host = try Friend("host", room), friend = try Friend("guest", room)
        let sender = host.sender, source = SilentComputer()
        defer { sender.stop(); friend.sender.stop() }
        var count = 0
        friend.sender.receiveComputerAudio = { _, _ in count += 1 }
        sender.makeComputerAudio = { _ in source }
        try #require(await comes { sender.hasCompany && friend.sender.hasCompany })
        await sender.startComputerAudio()
        try #require(await comes { sender.computerSound == .sharing })
        room.disconnect("host")
        try #require(await comes { room.openings == 3 })
        #expect(sender.computerSound == .waiting)
        source.emit?(Data(repeating: 1, count: 960))
        try await Task.sleep(for: .milliseconds(150))
        #expect(count == 0)
        room.snapshot("host", peers: ["guest"])
        try await Task.sleep(for: .milliseconds(100))
        #expect(sender.computerSound == .waiting)
        room.snapshot("host", peers: ["host", "guest"])
        #expect(await comes { sender.computerSound == .sharing })
    }

    @Test func reconnectingListenerReceivesSoundAgainOnlyOnAFreshChannel() async throws {
        let room = MemoryRoom(snapshotOnReconnect: true)
        let host = try Friend("host", room), listener = try Friend("guest", room)
        let sender = host.sender, receiver = listener.sender, source = SilentComputer()
        defer { sender.stop(); receiver.stop() }
        sender.makeComputerAudio = { _ in source }
        var heard = [Data]()
        receiver.receiveComputerAudio = { _, frame in heard.append(frame) }
        try #require(await comes { sender.hasCompany && receiver.hasCompany })
        await sender.startComputerAudio()
        try #require(await comes { receiver.links["host"]?.incomingSound?.readyState == .open })
        let old = try #require(receiver.links["host"]?.incomingSound)
        room.disconnect("guest")
        try #require(await comes {
            guard room.openings == 3, let current = receiver.links["host"]?.incomingSound else { return false }
            return old !== current && old.readyState == .closed && current.readyState == .open && sender.computerSound == .sharing
        })
        let frame = Data(repeating: 17, count: 960)
        try #require(await comes {
            if !heard.isEmpty { return true }
            source.emit?(frame)
            return false
        })
        #expect(heard.first == frame && !source.stopped)
    }

    @Test func repeatedSnapshotsCannotAuthorizeSoundForADifferentVisit() async throws {
        let room = MemoryRoom(), friend = try Friend("guest", room)
        let sender = friend.sender, source = SilentComputer()
        defer { sender.stop() }
        sender.makeComputerAudio = { _ in source }
        try #require(await comes { sender.ready })
        let replacement = ["actor_id": "guest", "session_id": "other", "acl_mode": "draw"]
        for _ in 0..<2 { room.snapshotPeers([replacement], to: "guest") }
        room.announce("barrier", to: "guest")
        try #require(await comes { sender.others.people["barrier"] != nil })
        await sender.startComputerAudio()
        #expect(sender.computerSound == .denied && source.emit == nil)
        room.snapshot("guest", peers: ["guest"])
        room.announce("confirmed", to: "guest")
        try #require(await comes { sender.others.people["confirmed"] != nil })
        await sender.startComputerAudio()
        #expect(sender.computerSound == .waiting && source.emit != nil)
        room.snapshotPeers([replacement], to: "guest")
        #expect(await comes { source.stopped && sender.computerSound == .denied })
    }

    @Test func rejoiningRetiresTheOldListenerEvenWhenThisMacWaitsForAnOffer() async throws {
        let room = MemoryRoom(), host = try Friend("host", room), friend = try Friend("guest", room)
        let sender = host.sender, source = SilentComputer()
        defer { sender.stop(); friend.sender.stop() }
        sender.makeComputerAudio = { _ in source }
        try #require(await comes { sender.hasCompany })
        await sender.startComputerAudio()
        try #require(await comes { sender.computerSound == .sharing })
        room.replace("guest", for: "host")
        #expect(await comes(within: 2) { !sender.hasCompany && sender.computerSound == .waiting })
    }

    @Test func permissionLossDoesNotWaitForARelayLookup() async throws {
        let room = MemoryRoom(), friend = try Friend("guest", room)
        let sender = friend.sender, source = SilentComputer()
        defer { room.resumeRelay(); sender.stop() }
        sender.makeComputerAudio = { _ in source }
        try #require(await comes { sender.ready })
        await sender.startComputerAudio()
        room.announce("caller", to: "guest")
        try #require(await comes { sender.others.people["caller"] != nil && sender.relayWaiterCount == 0 })
        room.suspendRelay()
        room.offerTo("guest", from: "caller", session: "visit-caller")
        try #require(await comes(within: 2) { room.waitingForRelay })
        room.restrictToWatching("guest")
        #expect(await comes(within: 1) { source.stopped && sender.computerSound == .off })
    }

    @Test func aHangingStopOwnsTheSourceAndBlocksRestartUntilItSettles() async throws {
        let room = MemoryRoom(), friend = try Friend("guest", room)
        let sender = friend.sender, first = SilentComputer(), next = SilentComputer()
        defer { sender.stop() }
        first.holdStop = true
        sender.makeComputerAudio = { _ in first }
        try #require(await comes { sender.ready })
        await sender.startComputerAudio()
        sender.stopComputerAudio()
        #expect(sender.computerSound == .stopping)
        sender.makeComputerAudio = { _ in next }
        await sender.startComputerAudio()
        #expect(next.emit == nil)
        #expect(await comes(within: 3) { sender.computerSound == .stopDelayed })
        first.finishStop?(true)
        sender.stopComputerAudio()
        #expect(sender.computerSound == .stopDelayed)
        first.finishStop?(false)
        #expect(sender.computerSound == .off)
        next.holdStop = true
        await sender.startComputerAudio()
        try #require(sender.computerSound == .waiting && next.emit != nil)
        sender.stopComputerAudio()
        first.finishStop?(false)
        #expect(sender.computerSound == .stopping)
        next.finishStop?(false)
        #expect(sender.computerSound == .off)
    }

    @Test func leavingDuringFailedCaptureShutdownClearsTheFailureAfterShutdown() async throws {
        let room = MemoryRoom(), friend = try Friend("guest", room)
        let sender = friend.sender, source = SilentComputer()
        defer { sender.stop() }
        source.holdStop = true
        sender.makeComputerAudio = { _ in source }
        try #require(await comes { sender.ready })
        await sender.startComputerAudio()
        source.end?()
        try #require(await comes { sender.computerSound == .stopping })
        sender.stop()
        #expect(sender.computerSound == .stopping)
        source.finishStop?(false)
        #expect(sender.computerSound == .off)
    }

    @Test func revokedOrAbsentPeersGetNoSoundHandshakeUntilTheyReturn() async throws {
        let room = MemoryRoom(), listener = try Friend("guest", room), sharer = try Friend("host", room)
        let sender = sharer.sender, receiver = listener.sender
        defer { sender.stop(); receiver.stop() }
        let source = SilentComputer()
        sender.makeComputerAudio = { _ in source }
        var heard: Data?
        receiver.receiveComputerAudio = { _, frame in heard = frame }
        try #require(await comes { sender.hasCompany && receiver.hasCompany })
        await sender.startComputerAudio()
        try #require(await comes { sender.computerSound == .sharing })
        let link = try #require(receiver.links["host"])
        for leave in [true, false] {
            // The sender can be open before the receiver handles didOpen.
            let frame = Data(repeating: leave ? 1 : 2, count: ComputerAudioCapture.format.bytesPerChunk)
            try #require(await comes {
                if heard == frame { return true }
                source.emit?(frame)
                return false
            })
            let old = try #require(link.incomingSound)
            try #require(link.advertisedSound && old.readyState == .open)
            if leave { room.leave("host", for: "guest") }
            else { room.restrictToWatching("host", for: "guest") }
            try #require(await comes { link.incomingSound == nil })
            receiver.tick()
            #expect(!link.advertisedSound)
            heard = nil
            receiver.hearComputer(link, old, frame) // A frame queued before permission changed.
            #expect(heard == nil)
            room.announce("host", to: "guest")
            try #require(await comes { link.incomingSound !== old && link.incomingSound?.readyState == .open && link.advertisedSound })
        }
    }

    @Test func aSnapshotReportsOnlyTheFinalSetOfListeners() async throws {
        let room = MemoryRoom(), host = try Friend("host", room)
        let one = try Friend("one", room), two = try Friend("two", room)
        let sender = host.sender
        defer { sender.stop(); one.sender.stop(); two.sender.stop() }
        sender.makeComputerAudio = { _ in SilentComputer() }
        try #require(await comes { sender.links.values.count == 2 && sender.links.values.allSatisfy { $0.checked } })
        await sender.startComputerAudio()
        try #require(await comes { sender.links.values.allSatisfy { $0.advertisedSound && $0.outgoingSound?.readyState == .open } })
        room.leave("two", for: "host")
        try #require(await comes { sender.links["two"]?.advertisedSound == false })
        var changes = [RoomVideoSender.ComputerSound]()
        sender.onComputerSound = { changes.append($0) }
        room.snapshot("host", peers: ["host", "two"])
        try #require(await comes { sender.links["one"]?.advertisedSound == false && sender.links["two"]?.advertisedSound == true })
        #expect(changes.isEmpty && sender.computerSound == .sharing)
    }

    @Test func aNewHandshakeCanOvertakeTheOldChannelsClose() async throws {
        let room = MemoryRoom(), host = try Friend("host", room), friend = try Friend("guest", room)
        let sender = host.sender
        defer { sender.stop(); friend.sender.stop() }
        sender.makeComputerAudio = { _ in SilentComputer() }
        try #require(await comes { sender.hasCompany && friend.sender.hasCompany })
        await sender.startComputerAudio()
        try #require(await comes { sender.computerSound == .sharing })
        let link = try #require(sender.links["guest"])
        let old = try #require(link.outgoingSound)
        try #require(old.readyState == .open)
        friend.sender.tell(["type": ComputerAudioCapture.channel], to: "host")
        try #require(await comes { link.outgoingSound !== old && link.outgoingSound?.readyState == .open })
        let current = link.outgoingSound
        link.dataChannelDidChangeState(old)
        await Task.yield()
        #expect(link.outgoingSound === current && sender.computerSound == .sharing)
    }

    @Test func rebuildingTheTransportKeepsOnlyCurrentMembershipPermissions() async throws {
        let room = MemoryRoom(), host = try Friend("host", room), friend = try Friend("guest", room)
        let sender = friend.sender
        defer { sender.stop(); host.sender.stop() }
        try #require(await comes { sender.hasCompany })
        #expect(sender.others.people["host"]?.mayPoint == true)
        let failed = try #require(sender.links["host"])
        sender.failedTransport(failed)
        try #require(await comes { sender.links["host"] !== failed })
        #expect(!sender.hasCompany && sender.others.people["host"]?.mayPoint == true)
        room.snapshot("guest", peers: ["guest"])
        #expect(await comes { sender.others.people["host"] == nil })
    }

    @Test func closingAnOutgoingChannelAllowsAFreshHandshakeAndIgnoresLateCallbacks() async throws {
        let room = MemoryRoom(), host = try Friend("host", room), friend = try Friend("guest", room)
        let sender = host.sender, source = SilentComputer()
        defer { sender.stop(); friend.sender.stop() }
        sender.makeComputerAudio = { _ in source }
        try #require(await comes { sender.hasCompany })
        await sender.startComputerAudio()
        try #require(await comes { sender.computerSound == .sharing })
        let link = try #require(sender.links["guest"])
        let old = try #require(link.outgoingSound)
        try #require(await comes { friend.sender.links["host"]?.incomingSound?.readyState == .open })
        let listener = try #require(friend.sender.links["host"])
        listener.stopHearingComputer()
        try #require(await comes { link.outgoingSound == nil && sender.computerSound == .waiting })
        friend.sender.tell(["type": ComputerAudioCapture.channel], to: "host")
        try #require(await comes { sender.computerSound == .sharing && listener.incomingSound?.readyState == .open })
        link.dataChannelDidChangeState(old)
        await Task.yield()
        #expect(link.outgoingSound != nil && link.outgoingSound !== old)
    }
}
