import Foundation
import Testing
@testable import XdiveCore

@Suite struct CallPresentationTests {
    @Test func whoIsHereWhoHearsAndWhoSpoke() {
        var call = CallPresentation()
        let present = (1...23).map { "bot-\($0)" }
        var event: [String: Any] = [
            "revision": 3, "sequence": 7, "room": "sample", "here": present + ["bot-1", "bot-2"],
            "members": Array(present.prefix(3)), "recipients": ["bot-2"],
            "speakers": ["bot-1"], "last_delivery": ["bot-3"],
            "activity": ["bot-1": "working", "bot-3": "memory_cleanup"]
        ]
        func apply() -> Bool { call.receive(event) }
        #expect(apply())
        #expect(call.here.count == 23)
        #expect(call.members.count == 3)
        #expect(call.recipients == ["bot-2"])
        #expect(call.speakers == ["bot-1"])
        #expect(call.activity["bot-1"] == "working")
        #expect(call.activity["bot-3"] == "memory_cleanup")
        #expect(call.activity["bot-4"] == nil)
        #expect(!apply())
        event["sequence"] = 5
        event["recipients"] = ["bot-1"]
        #expect(!apply())
        event["sequence"] = 8
        event["speakers"] = []
        event["mic_open"] = true
        #expect(apply())
        #expect(call.speakers.isEmpty)
        #expect(call.lastDelivery == ["bot-3"])
        event["sequence"] = 9
        event["held"] = true
        #expect(apply())
        #expect(call.recipients.isEmpty)
    }

    @Test func anyFaceCanReadItsOwnFacts() {
        var call = CallPresentation()
        call.receive(["revision": 1, "sequence": 1, "room": "sample", "here": ["a","b","c"],
                      "members": ["a","b"], "recipients": ["a"], "named": ["a"], "ringing": ["b"],
                      "activity": ["b":"working"], "away_until": ["c":"2030-01-01T00:00:00Z"],
                      "left": ["d"], "automatic": true, "auto_pickup": true])
        #expect(call.face("a").hears && call.face("a").named)
        #expect(call.face("b").member && call.face("b").ringing && !call.face("b").hears)
        #expect(call.face("b").activity == "working")
        #expect(call.face("c").backAt != nil)
        #expect(call.face("d").left && !call.face("d").here)
        #expect(call.automatic && call.autoPickup)
    }
}
