// Run with test-room-lists.sh. Mirrors the XdiveClientTests checks without building the full app.
private extension RoomKeyedQueues {
    var debugConsumerCount: Int { consumers.count }
}

private extension RoomOfferLedger {
    var debugEntryCount: Int { entries.count }
}

@main
struct RoomListsTest {
    @MainActor
    static func main() async {
        // 1. RoomOfferLedger: closed entry must drop its Entry/answer and ignore late finish(), while still rejecting replay.
        var ledger = RoomOfferLedger()
        var closedLeakedAnswer = false
        var closedStillRejected = false
        var earlierStillRejected = false
        do {
            for i in 0..<20 {
                let conn = "conn-\(i)"
                let v = try ledger.admit(conn, "sig-\(i)")
                precondition(v == .process)
                ledger.close(conn)
                ledger.finish(conn, "sig-\(i)", answer: ["sdp_sig": "late-\(i)"])
                if ledger.answer(conn, "sig-\(i)") != nil { closedLeakedAnswer = true }
            }
            do {
                _ = try ledger.admit("conn-0", "sig-new")
            } catch RoomOfferLedger.Failure.connectionEnded {
                closedStillRejected = true
            }
            let v1 = try ledger.admit("live", "s1")
            let v2 = try ledger.admit("live", "s2")
            precondition(v1 == .process && v2 == .process)
            do {
                _ = try ledger.admit("live", "s1")
            } catch RoomOfferLedger.Failure.replayed {
                earlierStillRejected = true
            }
            ledger.close("live")
        } catch {
            print("room-lists: unexpected ledger error \(error)")
            exit(2)
        }
        let ledgerOpenEntries = ledger.debugEntryCount

        // 2. RoomKeyedQueues: queues for finished/departed people must not linger.
        var ran = 0
        let queues = RoomKeyedQueues<Int> { _ in ran += 1 }
        for i in 0..<50 { queues.submit(i, key: "guest-\(i)") }
        let end = Date().addingTimeInterval(5)
        while ran < 50 && Date() < end { try? await Task.sleep(for: .milliseconds(5)) }
        try? await Task.sleep(for: .milliseconds(20))
        let queuesDone = queues.debugConsumerCount

        // 3. RoomCursorLane.slots: finished quiet cursors (and removed actors) must not linger.
        var lane = RoomCursorLane()
        for i in 0..<50 { lane.record(actor: "guest-\(i)", payload: "p-\(i)", now: 0) }
        _ = lane.due(now: 0)
        _ = lane.due(now: 0.3)
        let cursorSlotsAfterQuiet = lane.slots.count

        print("room-lists: ledgerOpenEntries=\(ledgerOpenEntries) closedLeakedAnswer=\(closedLeakedAnswer) closedRejected=\(closedStillRejected) earlierRejected=\(earlierStillRejected) lingeringQueues=\(queuesDone) lingeringCursorSlots=\(cursorSlotsAfterQuiet)")
        let ok = ledgerOpenEntries == 0
            && !closedLeakedAnswer
            && closedStillRejected
            && earlierStillRejected
            && queuesDone == 0
            && cursorSlotsAfterQuiet == 0
        exit(ok ? 0 : 1)
    }
}
