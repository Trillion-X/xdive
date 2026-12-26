import Testing
@testable import XdiveClient

@Suite struct RoomLineTests {
    /// A line that carries `mbit`. WebRTC is asked every tenth of a second.
    struct Road {
        var line = RoomLine(most: 60e6), t = 0.0, mbit = 8.0, guess = 2.0, packets = 0.0, heads = 0.0
        /// WebRTC sends no burst until then, and none before it knows what came of the last.
        var limited = 0.0, result: (at: Double, mbit: Double)?
        var bursts: [(at: Double, mbit: Double)] = []
        /// What of the line's time they took, in seconds.
        var took: Double { bursts.reduce(0) { $0 + $1.mbit * 0.015 / mbit } }

        mutating func go(_ seconds: Double) {
            for _ in 0..<Int((seconds * 10).rounded()) {
                t += 0.1
                if let its = result, t >= its.at { (guess, result) = (its.mbit, nil) }
                // Pictures, in packets of 1200 bytes.
                let now = (guess * 1e5 / 8 / 1200).rounded(.up)
                (packets, heads) = (packets + now, heads + now * 32)
                let most = line.burst(.init(carries: guess * 1e6, packets: packets, heads: heads), at: t)?.most
                if result == nil, t >= limited, let next = most, guess < next / 1e6 {
                    bursts.append((t, next / 1e6))
                    (packets, heads) = (packets + 5, heads + 400)
                    result = (t + 0.15, min(next / 1e6, mbit))
                }
                guess = min(guess * 1.008, line.limit / 1e6)
                if guess > mbit * 1.2 { guess = mbit * 0.85 }
            }
        }
        mutating func stall(_ seconds: Double) { (mbit, guess) = (0.15, 0.03); go(seconds) }
        /// It is back, and WebRTC sees the answers get sooner for a moment.
        mutating func back(_ mbit: Double, after: Double = 0.4) { (self.mbit, limited) = (mbit, t + after) }
    }

    @Test func aLineThatIsBackIsUsedAtOnce() {
        for after in [0.1, 0.4, 0.9] {
            var road = Road()
            road.go(20)
            #expect(road.bursts.isEmpty && !road.line.isThin, "WebRTC finds its way by itself here")
            for _ in 0..<2 {
                road.stall(3)
                #expect(road.line.isThin && road.bursts.count <= 6 && road.bursts.allSatisfy { $0.mbit == 1 }, "\(road.bursts)")
                road.bursts = []
                road.back(8, after: after)
                let back = road.t
                road.go(3)
                #expect(road.guess > 6 && !road.line.isThin, "\(road.bursts)")
                #expect(road.bursts.first { $0.mbit > 10 }.map { $0.at - back < after + 1.2 } == true && road.bursts.count <= 6, "\(road.bursts)")
                road.bursts = []
                road.go(20)
                #expect(road.bursts.isEmpty, "and then it is left alone: \(road.bursts)")
            }
        }
    }

    @Test func aLineThatStaysSlowerIsLeftAloneAfterAWhile() {
        var road = Road()
        road.go(20)
        road.stall(3)
        road.bursts = []
        road.back(1)
        road.go(2)
        #expect(road.guess > 0.8 && !road.line.isThin, "\(road.bursts)")
        road.go(58)
        #expect(road.took < 3 && !road.line.isThin, "\(road.took) \(road.bursts)")
        road.bursts = []
        road.go(600)
        #expect(road.took < 1, "\(road.took) \(road.bursts)")
    }

    /// Nobody's cursor may have to wait for bursts all the time.
    @Test func aLineThatStaysAlmostGoneIsTriedMoreAndMoreRarely() {
        var road = Road()
        road.go(20)
        road.stall(10)
        #expect(road.took < 1.2, "\(road.took) \(road.bursts)")
        road.bursts = []
        road.go(120)
        #expect(road.took < 2 && road.bursts.allSatisfy { $0.mbit <= 1 }, "\(road.took) \(road.bursts)")
        road.go(600)
        road.bursts = []
        road.go(600)
        #expect(road.bursts.isEmpty, "and then this is how the line is: \(road.bursts)")
    }

    /// From a wire to a radio, say.
    @Test func aLineThatOnlyGotSlowerIsNeverHeldBack() {
        var road = Road(mbit: 50, guess: 50)
        road.go(20)
        (road.mbit, road.guess) = (10, 10)
        for _ in 0..<600 {
            road.go(0.1)
            #expect(road.line.limit >= 15e6 && !road.line.isThin)
        }
        #expect(!road.line.isUrgent(at: road.t) && road.took < 3, "\(road.took) \(road.bursts)")
    }

    /// WebRTC goes on thinking that it carries 6 Mbit while nothing at all comes back.
    @Test func aDeadLineIsSeenByItsSilence() {
        var line = RoomLine(most: 60e6), heard = 0.0
        func ask(_ t: Double, hears: Bool) -> Bool {
            heard += hears ? 500 : 0
            #expect(line.burst(.init(carries: 6e6, packets: t * 100, heads: t * 3200, heard: heard), at: t) == nil && !line.fell)
            return line.isBack
        }
        for t in 1...20 { #expect(!ask(Double(t), hears: true) && !line.isUrgent(at: Double(t) + 1), "all is well") }
        #expect(!ask(21, hears: false) && !line.isUrgent(at: 21.4) && line.isUrgent(at: 21.5), "from now on ten times a second")
        #expect(!ask(21.6, hears: true), "what is lost in so short a time comes again by itself")
        for t in stride(from: 22.6, to: 25, by: 0.1) { #expect(!ask(t, hears: false)) }
        #expect(ask(25, hears: true), "it is back: a whole picture now")
        #expect(!ask(25.1, hears: true) && !line.isUrgent(at: 26), "once")
        #expect(line.isUrgent(at: 50) && !line.isUrgent(at: 56), "whoever stays away isn't asked about forever")
    }

    @Test func aLateAnswerAndAnotherWayAreNoSilence() {
        var line = RoomLine(most: 60e6)
        func isBack(_ heard: Double, at t: Double) -> Bool { _ = line.burst(.init(carries: 6e6, packets: t * 100, heads: t * 3200, heard: heard), at: t); return line.isBack }
        #expect(!isBack(1000, at: 1) && !isBack(9000, at: 4), "nobody looked for three seconds, and it went on all the time")
        #expect(!isBack(100_000, at: 5) && !isBack(500, at: 6) && !isBack(900, at: 7.1), "WebRTC took another way and counts anew")
        for t in stride(from: 8.1, to: 9.5, by: 0.1) { #expect(!isBack(900, at: t)) }
        #expect(!isBack(100, at: 9.5) && isBack(600, at: 9.6), "the way is forgotten while nothing comes: it is back only when something does")
    }

    @Test func itIsAskedAgainUntilABurstIsOut() {
        var line = RoomLine(most: 60e6)
        func hears(_ carries: Double, _ packets: Double, _ heads: Double, at t: Double) -> Double? { line.burst(.init(carries: carries, packets: packets, heads: heads), at: t)?.most }
        #expect(hears(6e6, 100, 3200, at: 1) == nil && !line.fell)
        #expect(hears(3e4, 110, 3520, at: 2) == nil && line.fell && line.isThin && !line.isUrgent(at: 2.4) && line.isUrgent(at: 2.5))
        for (i, t) in [2.5, 2.6, 2.7].enumerated() { #expect(hears(3e4, Double(120 + i), Double(3840 + i * 44), at: t) == 1e6 && !line.fell, "these are pictures") }
        #expect(hears(3e4, 127, 4320, at: 2.8) == nil && line.isUrgent(at: 2.9), "it is out, and what came of it is known soon")
        #expect(hears(9e5, 128, 4352, at: 2.9) == 3e6)
        #expect(hears(1.1e6, 140, 4736, at: 3) == nil && !line.isThin, "it thinks otherwise now, so one is out")
        for t in 4..<60 { #expect(hears(1.1e6, Double(140 + t * 100), Double(4736 + t * 3200), at: Double(t)) == nil, "this is what it carries now") }
        #expect(!line.isUrgent(at: 60))
    }
}
