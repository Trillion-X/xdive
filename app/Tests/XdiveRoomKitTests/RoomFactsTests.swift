import Foundation
import JavaScriptCore
import Network
import XCTest
@testable import XdiveRoomKit

/// The room as its server tells it: these are the server's own event names and shapes (signal_server.mjs, surface_room.mjs).
final class RoomFactsTests: XCTestCase {
    private func token(_ claims: String) -> String { "v1.\(RoomFragmentLink.base64URLEncode(Data(claims.utf8))).c2ln" }
    private func event(_ name: String, _ json: String) -> RoomEvent { RoomEvent(name: name, data: Data(json.utf8)) }

    private var guest: RoomFacts { RoomFacts(roomID: "r1", token: token(#"{"actor_id":"me-1","acl_mode":"view","is_host":false}"#)) }
    private let whole = #"""
    {"room_id":"r1","host_actor":"host","active_surface_id":"s1","last_cursor_handoff":null,"transport":{},"layers":{},
     "surfaces":[{"surface_id":"s1","title":"Mira's screen","width":3024,"height":1964,"frame_seq":0}],
     "peers":[{"actor_id":"host","actor_kind":"person","display_name":"Mira","acl_mode":"control","is_host":true,"session_id":"a"},
              {"actor_id":"me-1","actor_kind":"person","display_name":null,"acl_mode":"view","is_host":false,"session_id":"b"},
              {"actor_id":"helper","actor_kind":"quantum-local","display_name":"Ada","acl_mode":"draw","is_host":false,"session_id":"c"}]}
    """#

    func testTheStreamsLinesBecomeEvents() {
        var reader = RoomEventReader()
        let lines = [": keepalive", "event: peer.left", #"data: {"actor_id":"x"}"#, #"data: {"a":1}"#]
        XCTAssertEqual(lines.compactMap { reader.take(line: $0) }, [event("peer.left", #" {"actor_id":"x"}"#), event("message", #" {"a":1}"#)])
    }

    func testAWholeRoomIsReadAsTheServerWritesIt() throws {
        var facts = guest
        let news = facts.take(event("room.snapshot", whole))
        XCTAssertEqual(facts.me, "me-1")
        XCTAssertEqual(facts.snapshot.title, "Mira")
        XCTAssertEqual(facts.snapshot.wakeState, .awakeUnlocked)
        XCTAssertEqual(facts.snapshot.myPermission, .view)
        XCTAssertEqual(facts.snapshot.peers.map(\.permission), [.host, .view, .draw])
        XCTAssertEqual(facts.snapshot.peers[0].kind, .human)
        XCTAssertEqual(facts.snapshot.peers[2].kind, .custom("quantum-local"), "a kind the app does not know keeps its own name")
        XCTAssertEqual(facts.snapshot.surfaces.first?.label, "Mira's screen")
        XCTAssertEqual(try XCTUnwrap(facts.snapshot.surfaces.first).aspectRatio, 3024.0 / 1964.0, accuracy: 0.001)
        XCTAssertEqual(news, [], "whoever was here before this phone is no news")
    }

    func testAPermissionThatChangesIsFollowedAtOnceAndAnUnknownOneGivesTheLeast() {
        var facts = guest
        _ = facts.take(event("room.snapshot", whole))
        XCTAssertEqual(facts.take(event("acl.updated", #"{"actor_id":"me-1","acl_mode":"draw","revoked":false}"#)), [.mayNow(.draw)])
        XCTAssertEqual(facts.snapshot.myPermission, .draw)
        XCTAssertEqual(facts.take(event("acl.updated", #"{"actor_id":"me-1","acl_mode":"everything","revoked":false}"#)), [.mayNow(.view)])
        XCTAssertEqual(facts.take(event("acl.updated", #"{"actor_id":"host","acl_mode":"view","revoked":false}"#)), [])
        XCTAssertEqual(facts.snapshot.peers[0].permission, .host)
    }

    /// The first snapshot can be older than this phone's own way in, and the server never tells it that it came.
    func testThisPhoneIsInItsOwnRoomFromTheStart() {
        var facts = guest
        XCTAssertEqual(facts.snapshot.peers.map(\.id), ["me-1"])
        _ = facts.take(event("room.snapshot", #"{"room_id":"r1","peers":[{"actor_id":"host","actor_kind":"person","display_name":"Mira","acl_mode":"control","is_host":true}],"surfaces":[]}"#))
        XCTAssertEqual(facts.snapshot.peers.map(\.id), ["host", "me-1"])
        XCTAssertEqual(facts.take(event("acl.updated", #"{"actor_id":"me-1","acl_mode":"draw","revoked":false}"#)), [.mayNow(.draw)])
        XCTAssertEqual(facts.snapshot.myPermission, .draw)
    }

    func testASharedLinkAdoptsTheVisitorsOwnIdWithoutLeavingAPhantomLinkPeer() {
        var facts = RoomFacts(roomID: "r1", token: token(#"{"actor_id":"link","acl_mode":"draw","is_host":false}"#))
        let snap = #"""
        {"room_id":"r1","peers":[
          {"actor_id":"host","actor_kind":"person","display_name":"Mira","acl_mode":"control","is_host":true},
          {"actor_id":"link~abc1234567890123","actor_kind":"person","display_name":"Guest","acl_mode":"draw","is_host":false},
          {"actor_id":"link~def1234567890123","actor_kind":"person","display_name":"Guest 2","acl_mode":"draw","is_host":false}
        ],"surfaces":[]}
        """#
        _ = facts.take(event("room.snapshot", snap))
        XCTAssertFalse(facts.snapshot.peers.contains { $0.id == "link" }, "a shared link does not inject a phantom 'link' peer")
        facts.useVisitorID("link~abc1234567890123")
        XCTAssertEqual(facts.me, "link~abc1234567890123")
        XCTAssertEqual(facts.snapshot.myPermission, .draw)
        XCTAssertEqual(facts.take(event("acl.updated", #"{"actor_id":"link~abc1234567890123","acl_mode":"view","revoked":false}"#)), [.mayNow(.view)])
        XCTAssertEqual(facts.snapshot.myPermission, .view)
    }

    func testPeopleComeAndGoOnceEach() {
        var facts = guest
        _ = facts.take(event("room.snapshot", whole))
        let kai = #"{"peer":{"actor_id":"kai","actor_kind":"person","display_name":"Kai","acl_mode":"draw","is_host":false,"session_id":"d"}}"#
        XCTAssertEqual(facts.take(event("peer.joined", kai)).count, 1)
        XCTAssertEqual(facts.take(event("peer.joined", kai)), [], "a line that opens again is not a new person")
        XCTAssertEqual(facts.take(event("peer.left", #"{"actor_id":"kai","session_id":"d"}"#)).count, 1)
        XCTAssertEqual(facts.take(event("peer.left", #"{"actor_id":"kai","session_id":"d"}"#)), [])
        XCTAssertEqual(facts.take(event("acl.updated", #"{"actor_id":"helper","revoked":true,"surfaces_removed":[]}"#)).count, 1)
        XCTAssertEqual(facts.snapshot.peers.map(\.id), ["host", "me-1"])
        _ = facts.take(event("peer.left", #"{"actor_id":"host","session_id":"a"}"#))
        XCTAssertEqual(facts.snapshot.wakeState, .offline)
    }

    func testAnOpenMicrophoneAndWhoseVoiceALineCarries() {
        var facts = guest
        _ = facts.take(event("room.snapshot", whole))
        _ = facts.take(event("room.signal.voice_state", #"{"room_id":"r1","type":"voice_state","from_actor":"host","payload":{"presence":"speaking"}}"#))
        XCTAssertEqual(facts.snapshot.peers[0].presence, .speaking)
        _ = facts.take(event("room.snapshot", whole))
        XCTAssertEqual(facts.snapshot.peers[0].presence, .speaking, "a new line keeps what was known")
        _ = facts.take(event("webrtc.offer", #"{"from_actor":"host","sdp":{"type":"offer","sdp":"v=0\r\na=ice-ufrag:Zx9+\r\na=ice-pwd:p\r\n"}}"#))
        XCTAssertEqual(facts.voices, ["Zx9+": "host"])
    }

    func testOnlySomeoneInTheRoomCanAskAndTheServersNameForThemIsShown() {
        var facts = guest
        _ = facts.take(event("room.snapshot", whole))
        XCTAssertEqual(facts.take(event("room.signal.confirm_request", #"{"from_actor":"stranger","payload":{"id":"q","summary":"Open it"}}"#)), [])
        let asked = facts.take(event("room.signal.confirm_request", #"{"from_actor":"helper","payload":{"id":"q","actor_label":"Mira","summary":"Send the draft","risk":"destructive"}}"#))
        XCTAssertEqual(asked, [.asked(ConfirmActionItem(id: "q", actorID: "helper", actorLabel: "Ada", summary: "Send the draft", risk: "destructive"))])
        XCTAssertEqual(facts.take(event("room.signal.confirm_settled", #"{"from_actor":"helper","payload":{"action_id":"q"}}"#)), [.settled("q")])
        XCTAssertNil(facts.snapshot.pendingConfirm)
    }

    func testWhatChangesNothingLeavesTheRoomAsItIs() {
        var facts = guest
        _ = facts.take(event("room.snapshot", whole))
        let before = facts.snapshot
        for (name, said) in [("overlay.event", #"{"actor_id":"host","type":"cursor","x":0.4,"y":0.2}"#), ("webrtc.ice", #"{"from_actor":"host","candidate":{}}"#), ("something.new", "{}")] {
            XCTAssertEqual(facts.take(event(name, said)), [])
            XCTAssertEqual(facts.snapshot, before, name)
        }
    }

    func testTheEndSaysWhy() {
        var facts = guest
        XCTAssertEqual(facts.take(event("room.revoked", #"{"room_id":"r1","revoked":true,"reason":"host_stopped"}"#)), [.ended(.closed)])
        XCTAssertEqual(facts.take(event("room.revoked", #"{"room_id":"r1","revoked":true,"reason":"removed_by_host"}"#)), [.ended(.removed)])
    }

    func testThePageIsLoadedFromTheLinkAsItWasGiven() throws {
        let key = RoomFragmentLink.base64URLEncode(Data(repeating: 7, count: 32))
        let given = "https://join.goxdive.com/r/r1#t=tok&k=\(key)&m=host"
        XCTAssertEqual(try RoomFragmentLink.parse(given).pageURL.absoluteString, given)
        let app = try RoomFragmentLink.parse("xdive://room/r1#t=tok&k=\(key)&e=https://join.goxdive.com")
        XCTAssertEqual(app.pageURL.scheme, "https")
        XCTAssertEqual(app.pageURL.path, "/r/r1")
        XCTAssertNil(app.pageURL.query)
    }

    /// The page hides a stroke by the name it knows it by: its own first name, else the drawing's id and its place in it.
    func testADrawingFromThePhoneCanBeTakenBack() throws {
        let page = try XCTUnwrap(JSContext())
        page.exceptionHandler = { _, fault in XCTFail(fault?.toString() ?? "The script stopped") }
        page.evaluateScript("""
        var window = globalThis, navigator = {}, put = [], getComputedStyle = () => ({ display: 'none' });
        const piece = () => ({ classList: { add() {}, contains: () => false }, append() {}, getBoundingClientRect: () => ({ left: 0, top: 0, width: 400, height: 250 }) });
        var document = { readyState: 'loading', addEventListener() {}, createElement: piece, getElementById: piece, querySelectorAll: () => [], documentElement: piece() };
        """)
        page.evaluateScript(RoomPageScript.source)
        page.evaluateScript("""
        window.xdiveLayerBridge = { onEvent() {}, setState() {}, getState: () => ({ actor: 'phone' }), pushOperation: (operation) => put.push(operation) };
        window.xdiveLayerBridge.onEvent(() => {});
        window.__xdiveRoom.draw('mark:one', [[0.1, 0.1], [0.5, 0.5]], 'gold', 4, null);
        window.__xdiveRoom.erase('mark:two', ['mark:one']);
        const names = put[0].body.coordinate_sets.map((set, at) => set.refs?.[0] ?? `${put[0].id}:set:${at}`);
        """)
        XCTAssertEqual(page.evaluateScript("names.length")?.toInt32(), 1)
        XCTAssertEqual(page.evaluateScript("names.every((name) => put[1].body.effects.hide_refs.includes(name))")?.toBool(), true)
    }

    /// The page's key only turns the microphone the other way round, and the first time it takes a while to open. Whoever wants quiet
    /// stays quiet all the same: when they say so twice, and when they say so before it is open.
    func testWhoeverWantsQuietStaysQuiet() throws {
        let page = try XCTUnwrap(JSContext())
        page.exceptionHandler = { _, fault in XCTFail(fault?.toString() ?? "The script stopped") }
        page.evaluateScript("""
        var window = globalThis, navigator = {}, getComputedStyle = () => ({ display: 'none' }), setInterval = () => 0, told = [], sees = [];
        window.webkit = { messageHandlers: { xdiveRoom: { postMessage: (word) => { if (word.kind === 'state') told.push(word.voice); } } } };
        var MutationObserver = class { constructor(then) { this.then = then; } observe() { sees.push(this.then); } };
        var isOpen = false, hasMicrophone = false;
        const turn = (on) => { isOpen = on; sees.forEach((then) => then()); };
        const key = { classList: { contains: () => isOpen }, click() { if (hasMicrophone) turn(!isOpen); } };
        const opens = () => { hasMicrophone = true; turn(true); };
        const names = new Set(), whole = { append() {}, classList: { add: (name) => names.add(name), remove: (name) => names.delete(name), contains: (name) => names.has(name) } };
        var document = { readyState: 'complete', createElement: () => ({}), getElementById: (id) => id === 'btnDockVoice' ? key : null, querySelectorAll: () => [], documentElement: whole };
        """)
        page.evaluateScript(RoomPageScript.source)
        func isOpen(after calls: String) -> Bool? { page.evaluateScript("\(calls); isOpen")?.toBool() }
        XCTAssertEqual(isOpen(after: "__xdiveRoom.voice(true); __xdiveRoom.voice(false); opens()"), false, "It opened after they wanted quiet")
        XCTAssertEqual(isOpen(after: "__xdiveRoom.voice(true); __xdiveRoom.voice(true)"), true)
        XCTAssertEqual(isOpen(after: "__xdiveRoom.voice(false); __xdiveRoom.voice(false)"), false, "The second word for quiet opened it")
        XCTAssertEqual(page.evaluateScript("told.join()")?.toString(), "false,true,false", "The phone hears of every change at once")
    }

    func testAnswersTravelOnlyToWhoeverAsked() async throws {
        let server = try await RoomServer()
        let client = await RoomTransportClient(actionQueue: SurfaceActionQueue(storageKey: "room.test.\(UUID().uuidString)"))
        await client.connect(roomID: "r1", origin: server.origin, bearerToken: token(#"{"actor_id":"me-1","acl_mode":"draw"}"#))
        let phase = await client.phase
        XCTAssertEqual(phase, .connected)
        await client.respondToConfirm(item: ConfirmActionItem(id: "q", actorID: "helper", actorLabel: "Ada", summary: "Send"), allow: true)
        await client.sendActorSteer(targetIDs: ["helper"], text: "Slower", modality: "text")
        let sent = server.sent(to: "/rooms/r1/signal")
        XCTAssertEqual(sent.map { $0["type"] as? String }, ["confirm_decision", "voice_steer"])
        XCTAssertEqual(sent.map { $0["to_actor"] as? String }, ["helper", "helper"])
        XCTAssertEqual((sent[1]["payload"] as? [String: Any])?["text"] as? String, "Slower")
        // A refusal is an answer: the line is fine, and nothing is asked again.
        await client.emitCursorHandoff(toDeviceID: "x")
        let after = await client.phase, left = await client.actionQueue.count, says = await client.lastDeliveryNotice
        XCTAssertEqual(after, .connected)
        XCTAssertEqual(left, 0)
        XCTAssertEqual(says, "view-only peers may not do that")
        // What happens in the room is known the moment the server says it, while the stream stays open.
        server.tell("peer.joined", #"{"actor_id":"ada","peer":{"actor_id":"ada","actor_kind":"person","display_name":"Ada","acl_mode":"draw"}}"#)
        for _ in 0..<60 { if await client.snapshot?.peers.count == 2 { break }; try await Task.sleep(nanoseconds: 50_000_000) }
        let there = await client.snapshot?.peers.map(\.displayName)
        XCTAssertEqual(there, ["me-1", "Ada"])
        await client.disconnect()
    }

    /// The room page draws, and locks what it draws. A drawing or a ping that an older version of the app left waiting must
    /// not leave this phone in the clear, in no way and to no address.
    func testADrawingNeverLeavesInTheClear() async throws {
        let server = try await RoomServer()
        let queue = await SurfaceActionQueue(storageKey: "room.test.\(UUID().uuidString)")
        for kind in [SurfaceActionKind.spatialStroke, .pointPing] {
            await queue.enqueue(SurfaceAction(roomID: "r1", kind: kind, payloadJSON: Data(#"{"surface_id":"s","label":"pineapple","points":[{"u":0.123456,"v":0.5}]}"#.utf8)))
        }
        let client = await RoomTransportClient(actionQueue: queue)
        let key = RoomFragmentLink.base64URLEncode(Data(repeating: 7, count: 32)), pass = token(#"{"actor_id":"me-1","acl_mode":"draw"}"#)
        try await client.join(linkString: "\(server.origin.absoluteString)/r/r1#t=\(pass)&k=\(key)")
        let phase = await client.phase
        XCTAssertEqual(phase, .connected)
        for _ in 0..<60 { if await queue.count == 0 { break }; try await Task.sleep(nanoseconds: 50_000_000) }
        // Sent after them on the same line: once this is there, they would be too.
        await client.sendActorSteer(targetIDs: ["helper"], text: "Slower", modality: "text")
        XCTAssertEqual(server.sent(to: "/rooms/r1/signal").count, 1)
        XCTAssertFalse(server.everything.contains("pineapple") || server.everything.contains("0.123456"), "a drawing left this phone in the clear")
        await client.disconnect()
    }

    /// A shared link trades its first pass once for a visitor pass, then uses that visitor pass for its own stream,
    /// its signals, and the page URL (so a WebView reload after iOS kills the page comes back as the same visitor).
    func testASharedLinkExchangesItsPassOnceForBothTheStreamAndThePage() async throws {
        let sharedPass = token(#"{"actor_id":"link","acl_mode":"draw","is_host":false}"#)
        let visitorPass = token(#"{"actor_id":"link~abc1234567890123","via_actor":"link","acl_mode":"draw","is_host":false}"#)
        let server = try await RoomServer(visitorToken: visitorPass, visitorActorID: "link~abc1234567890123")
        let client = await RoomTransportClient(actionQueue: SurfaceActionQueue(storageKey: "room.test.\(UUID().uuidString)"))
        let key = RoomFragmentLink.base64URLEncode(Data(repeating: 7, count: 32))
        let hostFP = "wy0xxPZUDn-ISpi7G3OYJ01x5t3rk4IIXs7PV1hNKp8"
        try await client.join(linkString: "\(server.origin.absoluteString)/r/r1#t=\(sharedPass)&k=\(key)&f=\(hostFP)")
        let phase = await client.phase
        XCTAssertEqual(phase, .connected)

        let joins = server.sent(to: "/rooms/r1/join")
        XCTAssertEqual(joins.count, 1, "shared pass is exchanged once")
        XCTAssertEqual(joins.first?["visitor_pass"] as? Bool, true)
        XCTAssertFalse((joins.first?["visit_id"] as? String ?? "").isEmpty, "join carries a visit id")
        XCTAssertEqual(server.auths(for: "/rooms/r1/join"), ["Bearer \(sharedPass)"])
        XCTAssertEqual(server.auths(for: "/rooms/r1/events"), ["Bearer \(visitorPass)"], "event stream uses the visitor pass")

        let myID = await client.myID
        XCTAssertEqual(myID, "link~abc1234567890123")
        let room = await client.activeRoomURL
        let pageURL = try XCTUnwrap(room)
        let parsedPage = try RoomFragmentLink.parse(pageURL)
        XCTAssertEqual(parsedPage.token, visitorPass, "page URL carries the visitor pass so WebView reloads stay the same visitor")
        XCTAssertEqual(parsedPage.keyBase64URL, key)
        XCTAssertEqual(parsedPage.hostFingerprint, hostFP)

        await client.sendActorSteer(targetIDs: ["helper"], text: "Hello", modality: "text")
        XCTAssertEqual(server.auths(for: "/rooms/r1/signal"), ["Bearer \(visitorPass)"], "signals use the visitor pass")
        await client.disconnect()
    }

    /// Over the local network, if exchanging the shared pass at the relay fails (e.g. 429 room full or 500),
    /// the client must not report connected — same condition as on the usual relay path.
    func testLocalNetworkRouteDoesNotReportConnectedWhenRelayJoinFails() async throws {
        let sharedPass = token(#"{"actor_id":"link","acl_mode":"draw","is_host":false}"#)
        let key = RoomFragmentLink.base64URLEncode(Data(repeating: 7, count: 32))

        // 429 Room Full from relay while LAN healthz responds 200.
        let lan = try await RoomServer()
        let fullRelay = try await RoomServer(joinStatus: 429)
        let fullClient = await RoomTransportClient(actionQueue: SurfaceActionQueue(storageKey: "room.test.\(UUID().uuidString)"))
        try await fullClient.join(linkString: "\(fullRelay.origin.absoluteString)/r/r1#t=\(sharedPass)&k=\(key)", lanOrigin: lan.origin)
        let fullPhase = await fullClient.phase
        let fullEnd = await fullClient.end
        let fullMessage = await fullClient.lastErrorMessage
        let fullRoute = await fullClient.activeRoute
        XCTAssertNotEqual(fullPhase, .connected, "LAN route must not report connected when relay join returned 429")
        XCTAssertEqual(fullPhase, .revoked)
        XCTAssertEqual(fullEnd, .gone)
        XCTAssertEqual(fullMessage, "This room is full.")
        XCTAssertNil(fullRoute)
        await fullClient.disconnect()

        // 500 error from relay while LAN healthz responds 200: must not report connected either.
        let brokenRelay = try await RoomServer(joinStatus: 500)
        let brokenClient = await RoomTransportClient(actionQueue: SurfaceActionQueue(storageKey: "room.test.\(UUID().uuidString)"))
        try await brokenClient.join(linkString: "\(brokenRelay.origin.absoluteString)/r/r1#t=\(sharedPass)&k=\(key)", lanOrigin: lan.origin)
        let brokenPhase = await brokenClient.phase
        let brokenRoute = await brokenClient.activeRoute
        XCTAssertNotEqual(brokenPhase, .connected, "LAN route must not report connected when relay join threw an error")
        XCTAssertNil(brokenRoute)
        await brokenClient.disconnect()
    }
}

/// A room server that lives in the test: it opens the stream with one snapshot, takes signals, and refuses a cursor.
private final class RoomServer: @unchecked Sendable {
    let origin: URL
    private let door: NWListener
    private let lock = NSLock()
    private let visitorToken: String?
    private let visitorActorID: String?
    private let joinStatus: Int
    private var asked: [(path: String, auth: String?, body: Data)] = []
    private var streams: [NWConnection] = []

    init(visitorToken: String? = nil, visitorActorID: String? = nil, joinStatus: Int = 200) async throws {
        self.visitorToken = visitorToken
        self.visitorActorID = visitorActorID
        self.joinStatus = joinStatus
        let door = try NWListener(using: .tcp, on: .any)
        let port: UInt16 = await withCheckedContinuation { next in
            door.stateUpdateHandler = { if case .ready = $0 { door.stateUpdateHandler = nil; next.resume(returning: door.port!.rawValue) } }
            door.newConnectionHandler = { _ in }
            door.start(queue: .global())
        }
        self.door = door
        origin = URL(string: "http://127.0.0.1:\(port)")!
        door.newConnectionHandler = { [weak self] line in
            line.start(queue: .global())
            self?.read(line, Data())
        }
    }

    deinit { door.cancel() }

    func sent(to path: String) -> [[String: Any]] {
        lock.withLock { asked }.filter { $0.path == path }.compactMap { try? JSONSerialization.jsonObject(with: $0.body) as? [String: Any] }
    }

    func auths(for path: String) -> [String] {
        lock.withLock { asked }.filter { $0.path == path }.compactMap(\.auth)
    }

    /// Every address asked and every body sent, in one text.
    var everything: String { lock.withLock { asked }.map { $0.path + " " + String(decoding: $0.body, as: UTF8.self) }.joined(separator: "\n") }

    func tell(_ name: String, _ data: String) {
        for stream in lock.withLock({ streams }) { stream.send(content: Data("event: \(name)\ndata: \(data)\n\n".utf8), completion: .idempotent) }
    }

    private func read(_ line: NWConnection, _ had: Data) {
        line.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] more, _, isDone, _ in
            guard let self else { return }
            let all = had + (more ?? Data())
            guard let end = all.range(of: Data("\r\n\r\n".utf8)) else { return isDone ? () : read(line, all) }
            let head = String(decoding: all[..<end.lowerBound], as: UTF8.self), body = all[end.upperBound...]
            let headers = head.split(separator: "\r\n")
            let length = headers.first { $0.lowercased().hasPrefix("content-length:") }.flatMap { Int($0.dropFirst(15).trimmingCharacters(in: .whitespaces)) } ?? 0
            let auth = headers.first { $0.lowercased().hasPrefix("authorization:") }.map { String($0.dropFirst(14).trimmingCharacters(in: .whitespaces)) }
            guard body.count >= length else { return read(line, all) }
            answer(line, String(head.split(separator: " ")[1]), auth, Data(body))
        }
    }

    private func answer(_ line: NWConnection, _ path: String, _ auth: String?, _ body: Data) {
        lock.withLock { asked.append((path, auth, body)) }
        if path.hasSuffix("/events") {
            lock.withLock { streams.append(line) }
            line.send(content: Data("HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\n\r\nevent: room.snapshot\ndata: {\"room_id\":\"r1\",\"peers\":[],\"surfaces\":[]}\n\n".utf8), completion: .idempotent)
        } else if path.hasSuffix("/join"), joinStatus != 200 {
            let words = joinStatus == 429 ? #"{"error":"This link has reached the room limit","code":"VISITOR_LIMIT"}"# : #"{"error":"join failed"}"#
            line.send(content: Data("HTTP/1.1 \(joinStatus) Error\r\nContent-Type: application/json\r\nContent-Length: \(words.utf8.count)\r\nConnection: close\r\n\r\n\(words)".utf8), completion: .contentProcessed { _ in line.cancel() })
        } else if path.hasSuffix("/join"), let visitorToken, let visitorActorID {
            let words = #"{"ok":true,"token":"\#(visitorToken)","peer":{"actor_id":"\#(visitorActorID)","actor_kind":"person","display_name":"Guest","acl_mode":"draw","is_host":false,"session_id":"s1"},"snapshot":{"room_id":"r1","peers":[],"surfaces":[]}}"#
            line.send(content: Data("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: \(words.utf8.count)\r\nConnection: close\r\n\r\n\(words)".utf8), completion: .contentProcessed { _ in line.cancel() })
        } else {
            let isRefused = path.hasSuffix("/handoff"), words = isRefused ? #"{"error":"view-only peers may not do that"}"# : #"{"ok":true,"delivered":1}"#
            line.send(content: Data("HTTP/1.1 \(isRefused ? "403 Forbidden" : "200 OK")\r\nContent-Type: application/json\r\nContent-Length: \(words.utf8.count)\r\nConnection: close\r\n\r\n\(words)".utf8), completion: .contentProcessed { _ in line.cancel() })
        }
    }
}
