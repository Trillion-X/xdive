import Foundation
import Testing
@testable import XdiveClient

/// Waits for what a room test expects, up to half a minute. A fixed short wait runs out on a busy Mac.
@MainActor
func roomSettles(_ what: @MainActor () -> Bool) async -> Bool {
    let end = Date().addingTimeInterval(30)
    while !what(), Date() < end { try? await Task.sleep(for: .milliseconds(5)) }
    return what()
}

/// What each person's work did, and a gate that holds the named work until the test opens it.
@MainActor
private final class Work {
    var started: [String] = []
    var finished: [String] = []
    var held: Set<String> = []

    func run(_ item: String) async {
        started.append(item)
        while held.contains(item) { try? await Task.sleep(for: .milliseconds(5)) }
        finished.append(item)
    }
}

@MainActor
@Test func aSlowPersonDelaysNobodyElse() async throws {
    let work = Work()
    work.held = ["slow"]
    let queues = RoomKeyedQueues<String> { await work.run($0) }
    queues.submit("slow", key: "owen")
    queues.submit("quick", key: "maya")
    #expect(await roomSettles { work.finished == ["quick"] })
    work.held = []
    #expect(await roomSettles { work.finished == ["quick", "slow"] })
}

@MainActor
@Test func oneSlowPersonsWorkRunsInOrder() async throws {
    let work = Work()
    work.held = ["offer"]
    let queues = RoomKeyedQueues<String> { await work.run($0) }
    for item in ["offer", "answer", "ice"] { queues.submit(item, key: "owen") }
    #expect(await roomSettles { work.started == ["offer"] })
    try await Task.sleep(for: .milliseconds(50))
    #expect(work.started == ["offer"], "the next one began before the first had finished")
    work.held = []
    #expect(await roomSettles { work.finished == ["offer", "answer", "ice"] })
}

@MainActor
@Test func aCancelledPersonsQueuedWorkIsDropped() async throws {
    let work = Work()
    work.held = ["first"]
    let queues = RoomKeyedQueues<String> { await work.run($0) }
    queues.submit("first", key: "owen")
    #expect(await roomSettles { work.started == ["first"] })
    queues.submit("second", key: "owen")
    queues.cancel("owen")
    work.held = []
    #expect(await roomSettles { work.finished == ["first"] })
    try await Task.sleep(for: .milliseconds(100))
    #expect(work.started == ["first"], "work queued before the cancel still ran")
}

@MainActor
@Test func finishedQueuesAreRemoved() async {
    let work = Work()
    let queues = RoomKeyedQueues<String> { await work.run($0) }
    for i in 0..<50 { queues.submit("msg-\(i)", key: "guest-\(i)") }
    #expect(await roomSettles { work.finished.count == 50 && queues.activeCount == 0 })
    #expect(queues.activeCount == 0)
}

@MainActor
@Test func aReturningPeerWaitsForAnAlreadyStartedDescription() async {
    let (release, gate) = AsyncStream<Void>.makeStream()
    let work = Work()
    let queues = RoomKeyedQueues<String> { item in
        work.started.append(item)
        if item == "applying" {
            // Native description callbacks finish even when the caller was cancelled.
            let completion = Task { for await _ in release {} }
            await completion.value
        }
        work.finished.append(item)
    }
    queues.submit("applying", key: "remote")
    #expect(await roomSettles { work.started == ["applying"] })
    queues.submit("obsolete", key: "remote")
    queues.cancel("remote", keepingOrder: true)
    queues.submit("return", key: "remote")
    queues.submit("independent", key: "other")
    #expect(await roomSettles { work.finished.contains("independent") })
    #expect(work.started == ["applying", "independent"])
    gate.finish()
    #expect(await roomSettles { queues.activeCount == 0 })
    #expect(work.finished == ["independent", "applying", "return"])
}
