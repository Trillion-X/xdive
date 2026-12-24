import Foundation
import Testing
@testable import XdiveClient

private func parse(_ bytes: [UInt8]) -> [RoomEventStreamParser.Event] {
    var parser = RoomEventStreamParser()
    var events: [RoomEventStreamParser.Event] = []
    for byte in bytes {
        if let event = parser.accept(byte) { events.append(event) }
    }
    return events
}

@Test func crlfLinesEndEventsLikeLf() {
    let events = parse(Array("event: room_person_joined\r\ndata: {\"a\":1}\r\n\r\n".utf8))
    #expect(events == [.init(name: "room_person_joined", data: "{\"a\":1}")])
}

@Test func aCharacterCutAcrossChunksIsReadWhole() {
    // Feeding one byte at a time cuts the two-byte "ë" between chunks; it must come out intact.
    let events = parse(Array("data: {\"name\":\"Zoë\"}\n\n".utf8))
    #expect(events == [.init(name: "message", data: "{\"name\":\"Zoë\"}")])
}

@Test func commentLinesAreIgnoredAndAloneMakeNoEvent() {
    let events = parse(Array(": keepalive\n\n: ping\ndata: x\n\n".utf8))
    #expect(events == [.init(name: "message", data: "x")])
}

@Test func severalDataLinesInOneEventAreJoinedWithANewline() {
    let events = parse(Array("data: {\"a\":\ndata: 1}\n\n".utf8))
    #expect(events == [.init(name: "message", data: "{\"a\":\n1}")])
}

@Test func anEventWithoutDataIsNotDispatched() {
    #expect(parse(Array("event: acl.updated\n\n".utf8)).isEmpty)
}

@Test func theEventNameResetsAfterEachEvent() {
    let events = parse(Array("event: a\ndata: 1\n\ndata: 2\n\n".utf8))
    #expect(events == [.init(name: "a", data: "1"), .init(name: "message", data: "2")])
}

@Test func twoEventsInOneChunkBothArrive() {
    let events = parse(Array("data: 1\n\ndata: 2\n\n".utf8))
    #expect(events.count == 2)
}
