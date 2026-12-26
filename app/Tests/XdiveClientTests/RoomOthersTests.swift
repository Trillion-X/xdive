import Foundation
import Testing
import WebRTC
import enum XdiveCore.RoomDataSeal
@testable import XdiveClient

@MainActor
@Suite struct RoomOthersTests {
    private let key = Data(repeating: 7, count: 32)
    private let factory = RTCPeerConnectionFactory()

    /// Ana hosts and shares one screen, Ben joined too, Cat may only watch.
    private func room() -> RoomOthers {
        let others = RoomOthers()
        others.people = ["ana": .init(name: "Ana", mayPoint: true), "ben": .init(name: "Ben", mayPoint: true), "cat": .init(name: "Cat", mayPoint: false)]
        let track = factory.videoTrack(with: factory.videoSource(), trackId: "t")
        others.screens([RoomScreen(from: "ana", name: "Ana", surfaceID: "s1", size: CGSize(width: 1920, height: 1080), track: track)])
        return others
    }

    private func say(_ message: [String: Any], from sender: String, to others: RoomOthers, sealedWith other: Data? = nil) throws {
        let plain = try JSONSerialization.data(withJSONObject: message)
        let envelope = try RoomDataSeal.seal(plain, keyData: other ?? key, roomID: "r", surfaceID: "s1", actorID: sender, seq: 1)
        let sealed = try JSONSerialization.jsonObject(with: JSONEncoder().encode(envelope))
        let wire = String(decoding: try JSONSerialization.data(withJSONObject: ["encrypted": true, "envelope": sealed]), as: UTF8.self)
        others.heard(wire, from: sender, roomID: "r", key: key)
    }

    private func event(_ kind: String, _ more: [String: Any] = [:], by actor: String = "ben") -> [String: Any] {
        ["type": "overlay.event", "event": more.merging(["kind": kind, "actor_id": actor, "surface_id": "s1"]) { mine, _ in mine }]
    }

    /// The main thread has something else to do, as it has on a busy Mac: what comes next comes late.
    private func beBusy(_ seconds: Double) { Thread.sleep(forTimeInterval: seconds) }

    private let points: [[String: Any]] = [["u": 0.1, "v": 0.1], ["u": 0.5, "v": 0.5]]

    @Test func aFriendsLineIsShownAndTheirErasingTakesItAway() throws {
        let others = room()
        try say(event("stroke", ["item_id": "a", "points": points, "color": "#00FF00"]), from: "ben", to: others)
        #expect(others.lines.map(\.points) == [[CGPoint(x: 0.1, y: 0.1), CGPoint(x: 0.5, y: 0.5)]] && others.lines.first?.colour == "#00FF00")
        // Nobody erases what somebody else drew.
        try say(event("erase", ["item_id": "a"], by: "ana"), from: "ana", to: others)
        #expect(others.lines.count == 1)
        try say(event("erase", ["item_id": "a"]), from: "ben", to: others)
        #expect(others.lines.isEmpty)
    }

    @Test func thePagesPenAndEraserWork() throws {
        let others = room()
        func mark(_ body: [String: Any], id: String) -> [String: Any] {
            ["channel": "sl", "event_type": "mark:operation", "surface_id": "s1", "actor_id": "ben",
             "payload": ["coord_space": "picture-norm-v1", "operation": ["id": id, "body": body]]]
        }
        let set: [String: Any] = ["points": [["values": [0.1, 0.1]], ["values": [0.2, 0.2]]]]
        try say(mark(["coordinate_sets": [set, set]], id: "m"), from: "ben", to: others)
        #expect(others.lines.count == 2)
        try say(mark(["effects": ["hide_refs": ["m:set:0"]]], id: "e1"), from: "ben", to: others)
        #expect(others.lines.map(\.id) == ["ben/m:set:1"])
        try say(mark(["effects": ["hide_refs": ["m"]]], id: "e2"), from: "ben", to: others)
        #expect(others.lines.isEmpty)
    }

    @Test func whatIsNotAllowedIsDropped() throws {
        let others = room()
        let stroke = ["item_id": "a", "points": points] as [String: Any]
        try say(event("stroke", stroke, by: "cat"), from: "cat", to: others) // may only watch
        try say(event("stroke", stroke, by: "ana"), from: "ben", to: others) // speaks for another person
        try say(event("stroke", stroke), from: "ben", to: others, sealedWith: Data(repeating: 8, count: 32)) // another room's key
        try say(event("stroke", stroke), from: "dan", to: others) // nobody here
        others.heard(#"{"type":"overlay.event","event":{"kind":"stroke"}}"#, from: "ben", roomID: "r", key: key) // not sealed
        #expect(others.lines.isEmpty)
    }

    @Test func cursorsStandOnThePictureUnderTheirNamesAndLeave() async throws {
        let others = room()
        try say(event("cursor", ["u": 0.5, "v": 0.5]), from: "ben", to: others)
        // The host speaks for their own AI.
        try say(event("cursor", ["u": 0.2, "v": 0.2, "display_name": "Claude", "actor_kind": "ai"], by: "ai-claude"), from: "ana", to: others)
        #expect(await roomSettles { Set(others.cursors.shown.map(\.name)) == ["Ben", "Claude"] })
        #expect(others.cursors.shown.allSatisfy { $0.screen == others.place(of: "s1") })
        others.gone("ana", removed: false)
        beBusy(2.1)
        #expect(await roomSettles { others.cursors.shown.map(\.name) == ["Ben"] })
    }

    @Test func aCursorDoesHereWhatItDidThereAndComesWithoutItWhenThatIsWrong() async throws {
        let others = room(), place = others.place(of: "s1")
        try say(event("cursor", ["u": 0.1, "v": 0.5]), from: "ben", to: others)
        #expect(await roomSettles { !others.cursors.shown.isEmpty })
        let ben = try #require(others.cursors.shown.first)
        let wrong: [[String: Any]] = [["what": 7, "run": 3], ["what": "clicks", "run": -1], ["what": String(repeating: "a", count: 25), "run": 3]]
        for (number, did) in wrong.enumerated() {
            let u = 0.3 + 0.2 * Double(number)
            try say(event("cursor", ["u": u, "v": 0.5, "did": did]), from: "ben", to: others)
            #expect(await roomSettles { abs(ben.place.tip.x - place.minX - u * place.width) < 2 })
            #expect(ben.arrow == nil && ben.clicks == 0)
        }
        try say(event("cursor", ["u": 0.5, "v": 0.5, "did": ["what": "clicks", "run": 3]]), from: "ben", to: others)
        #expect(await roomSettles { ben.clicks > 0 }, "it comes with the next step of the cursors")
        #expect(ben.clicks == 1)
    }

    @Test func somebodyRemovedTakesTheirLinesWithThem() throws {
        let others = room()
        for who in ["ana", "ben"] { try say(event("stroke", ["item_id": "a", "points": points], by: who), from: who, to: others) }
        others.gone("ben", removed: false)
        #expect(others.lines.count == 2)
        others.gone("ben", removed: true)
        #expect(others.lines.map(\.from) == ["ana"])
    }
}
