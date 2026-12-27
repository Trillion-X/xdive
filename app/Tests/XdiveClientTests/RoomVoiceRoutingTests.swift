import Foundation
import Testing
@testable import XdiveClient

@MainActor
private final class Samples: RoomVoiceTrack {
    var isEnabled = false
}

@MainActor
private final class Listener: RoomVoiceLink {
    let remoteID: String
    var voiceReady = true
    var accepts = true
    var outgoing: Samples?
    var heard = [Int]()
    init(_ id: String) { remoteID = id }
    func attachVoice(_ track: Samples?) -> Bool {
        guard accepts else { return false }
        outgoing = track
        return true
    }
    func sample(_ number: Int) {
        if outgoing?.isEnabled == true { heard.append(number) }
    }
}

@MainActor
struct RoomVoiceRoutingTests {
    private let a = Listener("a"), b = Listener("b"), c = Listener("c")
    private var links: [Listener] { [a, b, c] }
    private let route = RoomVoiceRouting<Listener>()
    private func snapshot(_ revision: Int, _ recipients: [String], members: [String] = ["me", "a", "b", "c"]) -> [String: Any] {
        ["revision": revision, "allowed": ["me", "a", "b", "c"], "members": members, "recipients": recipients]
    }

    @Test func privateFromFirstSampleUntilLoss() throws {
        route.receive(snapshot(1, ["b"]), selfID: "me", links: links)
        #expect(!route.talking)
        #expect(route.open(links: links, make: Samples.init))
        let old = try #require(b.outgoing)
        links.forEach { $0.sample(1) }
        route.receive(snapshot(2, ["b"]), selfID: "me", links: links)
        route.receive(snapshot(1, ["a", "b", "c"]), selfID: "me", links: links)
        links.forEach { $0.sample(2) }
        route.receive(snapshot(3, [], members: ["me", "a", "c"]), selfID: "me", links: links)
        #expect(!old.isEnabled)
        links.forEach { $0.sample(3) }
        route.receive(snapshot(4, ["a", "b", "c"]), selfID: "me", links: links)
        links.forEach { $0.sample(4) }
        #expect(a.heard.isEmpty && b.heard == [1, 2] && c.heard.isEmpty)
        #expect(!route.talking)
    }

    @Test func replacementAndDisconnectNeedNewConsent() {
        route.receive(snapshot(1, ["b"]), selfID: "me", links: links)
        #expect(route.open(links: links, make: Samples.init))
        let replacement = Listener("b")
        route.recheck(links: [a, replacement, c])
        #expect(!route.talking && replacement.outgoing == nil && b.outgoing == nil)
        route.disconnect(links: links)
        #expect(!route.open(links: links, make: Samples.init))
        route.receive(snapshot(6, ["a", "b", "c"]), selfID: "me", links: links)
        #expect(!route.talking && links.allSatisfy { $0.outgoing == nil })
    }

    @Test func nobodyOrUnconfirmedNeverOpens() {
        var creations = 0
        let make = { creations += 1; return Samples() }
        for (revision, ids) in [[], ["x"], ["me"], ["b"]].enumerated() {
            b.voiceReady = false
            route.receive(snapshot(revision, ids), selfID: "me", links: links)
            #expect(!route.open(links: links, make: make))
        }
        #expect(creations == 0)
        b.voiceReady = true
        b.accepts = false
        route.receive(snapshot(4, ["a", "b"]), selfID: "me", links: links)
        #expect(!route.open(links: links, make: make))
        #expect(links.allSatisfy { $0.outgoing == nil })
        #expect(!route.talking)
    }

    @Test func mutedMembershipAndInvalidUpdates() {
        route.receive(snapshot(1, [], members: ["a", "b"]), selfID: "me", links: links)
        #expect(!route.hears(b) && !route.open(links: links, make: Samples.init))
        route.receive(snapshot(2, ["b"]), selfID: "me", links: links)
        #expect(route.hears(a) && route.hears(b) && !route.talking)
        #expect(route.open(links: links, make: Samples.init))
        route.receive(["revision": 3, "members": ["me", "b"]], selfID: "me", links: links)
        #expect(!route.talking && !route.hears(b))
        route.receive(snapshot(4, ["a", "b"]), selfID: "me", links: links)
        #expect(!route.talking)
    }

    @Test func missingRevisionsAndConflictingSnapshotsPause() {
        route.receive(snapshot(1, ["b"]), selfID: "me", links: links)
        #expect(route.open(links: links, make: Samples.init))
        route.receive(snapshot(3, ["b"]), selfID: "me", links: links)
        #expect(!route.talking)
        #expect(route.open(links: links, make: Samples.init))
        route.receive(snapshot(3, ["a", "b", "c"]), selfID: "me", links: links)
        #expect(!route.talking && route.snapshot == nil)
    }

    @Test func revokeAndReconnectWithoutChangingAudience() {
        route.receive(snapshot(1, ["b"]), selfID: "me", links: links)
        #expect(route.open(links: links, make: Samples.init))
        b.voiceReady = false
        route.recheck(links: links)
        b.voiceReady = true
        route.recheck(links: links)
        links.forEach { $0.sample(1) }
        #expect(!route.talking && b.heard.isEmpty)
        #expect(route.open(links: links, make: Samples.init))
        var revoked = snapshot(2, [], members: ["a", "b", "c"])
        revoked["allowed"] = ["a", "b", "c"]
        route.receive(revoked, selfID: "me", links: links)
        #expect(!route.talking && !route.hears(b))
        route.receive(snapshot(3, ["b"]), selfID: "me", links: links)
        #expect(!route.talking)
    }

    @Test func switchingDisablesOldSourceAndRequiresReadback() throws {
        route.receive(snapshot(1, ["a", "b", "c"]), selfID: "me", links: links)
        #expect(route.open(links: links, make: Samples.init))
        let old = try #require(a.outgoing)
        #expect(route.close(links: links))
        #expect(!old.isEnabled && links.allSatisfy { $0.outgoing == nil })
        route.receive(snapshot(2, ["b"]), selfID: "me", links: links)
        #expect(route.open(links: links, make: Samples.init))
        links.forEach { $0.sample(9) }
        #expect(a.heard.isEmpty && b.heard == [9] && c.heard.isEmpty)
        b.accepts = false
        #expect(!route.close(links: links))
        #expect(!route.open(links: links, make: Samples.init))
        links.forEach { $0.sample(10) }
        #expect(b.heard == [9])
    }

    @Test func ringingCannotClaimSomebodyIsAlreadyListening() {
        var event = snapshot(1, [], members: ["me"])
        event["ringing"] = ["me"]
        route.receive(event, selfID: "me", links: links)
        #expect(route.snapshot == nil)
        event["ringing"] = ["a"]
        route.receive(event, selfID: "me", links: links)
        #expect(route.joined)
        #expect(!route.open(links: links, make: Samples.init))
    }
}
