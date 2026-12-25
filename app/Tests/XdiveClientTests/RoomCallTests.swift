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
    private var cutOff: String?
    private var unsent = 0
    /// How many offers could not leave the one who is cut off.
    var offersLost: Int { lock.withLock { unsent } }

    /// Nothing this person sends arrives.
    func loses(_ id: String) { lock.withLock { cutOff = id } }

    /// Their line to the server is open again: the server says who is here, as it does to everybody who opens one.
    func isBack(_ id: String) {
        let (line, others) = lock.withLock { () -> ((@Sendable (String, [String: Any]) -> Void)?, [String]) in
            cutOff = nil
            return (tell[id], here.filter { $0 != id })
        }
        line?("room.snapshot", ["peers": others.map(person)])
    }

    private func person(_ id: String) -> [String: Any] {
        ["actor_id": id, "session_id": "visit-\(id)", "display_name": id, "acl_mode": "draw", "is_host": id == "host"]
    }

    func call(origin: URL, method: String, path: String, token: String, body: [String: Any]?) async throws -> [String: Any] {
        let route = path.split(separator: "/").last.map(String.init) ?? ""
        if route == "join" {
            let others = lock.withLock { () -> [String] in
                defer { here.append(token) }
                return here
            }
            for other in others { lock.withLock { tell[other] }?("peer.joined", ["peer": person(token)]) }
            return ["peer": person(token), "snapshot": ["host_actor": "host", "peers": others.map(person)]]
        }
        let isLost = lock.withLock { () -> Bool in
            guard token == cutOff else { return false }
            if route == "offer" { unsent += 1 }
            return true
        }
        if isLost { throw URLError(.notConnectedToInternet) }
        if ["offer", "answer", "ice"].contains(route), var body, let to = body["to_actor"] as? String {
            (body["from_actor"], body["from_session"]) = (token, "visit-\(token)")
            lock.withLock { tell[to] }?("webrtc.\(route)", body)
        }
        return [:]
    }

    func readEvents(origin: URL, roomID: String, token: String, onOpen: @escaping @Sendable () -> Void,
                    onEvent: @escaping @Sendable (String, [String: Any]) -> Void) async throws {
        lock.withLock { tell[token] = onEvent }
        onOpen()
        try await Task.sleep(for: .seconds(3600))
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
                                 onBuffer: @escaping @Sendable (CVPixelBuffer) -> Void, onEnded: @escaping @Sendable (String) -> Void) async -> ActorSurfaceStreamToken? { nil }

    func startDisplayBufferStream(actorID: String, displayID: CGDirectDisplayID, label: String, maxEdgePx: Int, maxFPS: Int, keepOut: ScreenKeepOutInputs,
                                  onBuffer: @escaping @Sendable (CVPixelBuffer) -> Void, onEnded: @escaping @Sendable (String) -> Void) async -> ActorSurfaceStreamToken? {
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "made-up-screen"))
        timer.schedule(deadline: .now(), repeating: 1.0 / 30)
        timer.setEventHandler { [weak self] in
            guard let self, moves, let picture = next() else { return }
            onBuffer(picture)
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
