import Foundation
import WebRTC

/// Finds out at once how much a person's line carries again after it was almost gone.
///
/// By itself WebRTC goes on from next to nothing then, and up by a few percent a second: after three bad seconds a friend got one picture
/// a second for half a minute. But whenever the most it may send is raised, it sends one burst of 15 ms that fast, and knows from the
/// answers what the line takes. So a line that is down gets a small burst again and again, the more rarely the longer it is down. When
/// one gets through, the next is three times as fast, until one doesn't: that is what the line carries now.
struct RoomLine {
    /// What WebRTC says about a line: the bits a second it is taken to carry, and how many packets were sent, with how many bytes in them
    /// that are no part of a picture.
    struct Says: Sendable { var carries = 0.0, packets = 0.0, heads = 0.0 }

    /// The most it may ever be sent, and the most right now, in bits a second.
    let most: Double
    private(set) var limit: Double
    /// So little gets through that only a small picture is worth sending.
    private(set) var isThin = false
    /// It went down just now. What waits for it is old, and more than it carries in seconds.
    private(set) var fell = false
    /// What it carried before, and since when it carries far less than that.
    private var carried = 0.0, down: Double?
    /// The last WebRTC said. It says none while too much waits for the line.
    private var guess = 0.0
    /// When a line that is down gets its next burst, when the last one was asked for, and how often. Zero: it is out.
    private var next = 0.0, asked = -Double.infinity, times = 0
    private var last = Says()

    /// It is to be looked at ten times a second now, for a burst is due, on its way, or just came back. Otherwise it may take a while.
    func isUrgent(at now: Double) -> Bool { down != nil && times == 0 && now >= next || now < asked + (times > 0 ? 3 : 1) }

    /// How fast the first burst is. A line that is almost gone still carries that in a moment.
    private static let first = 1e6

    init(most: Double) { (self.most, limit) = (most, most) }

    /// When WebRTC is to send a burst now: what it takes the line to carry, and the most it may send from now on. Raising that is what
    /// makes it send one. While answers get later or sooner it sends none, so it is asked again and again until one is out.
    mutating func burst(_ says: Says, at now: Double) -> (guess: Double, most: Double)? {
        defer { last = says }
        carried = max(carried, says.carries)
        if says.carries > 0 { guess = says.carries }
        fell = down == nil && says.carries < carried / 4
        if fell { (down, next) = (now, now + 0.5) }
        if times > 0, isOut(says) {
            times = 0
            // The longer nothing gets through, the more likely it is that this is how the line is now.
            if let down { (next, carried) = (now + min(16, max(0.5, (now - down) / 4)), carried * 0.9) }
            if says.carries > carried / 4 { down = nil }
        }
        // It got through, or it is time for another one.
        if limit < most, says.carries > limit * 0.7 {
            (carried, down) = (says.carries, nil)
            ask(limit * 3, now)
        } else if down != nil, times == 0, now >= next {
            ask(max(min(carried, Self.first), says.carries * 3), now)
        }
        // Until the first burst since it went down is out, nobody knows how little it carries.
        let isKnown = down.map { asked > $0 && times == 0 } ?? true
        isThin = isThin ? !isKnown || says.carries < 5e5 : says.carries < (fell ? 2e6 : 2.5e5) && carried > 0
        times += times > 0 ? 1 : 0
        return times > 0 ? (guess, limit) : nil
    }

    private mutating func ask(_ rate: Double, _ now: Double) { (limit, asked, times) = (min(most, rate), now, 1) }

    /// A burst is filled up with packets that are nearly all head. On a line that carries more that isn't seen for sure. There WebRTC
    /// thinks otherwise of the line at once, while by itself it changes its mind by less than a hundredth between two looks. And it isn't
    /// asked forever.
    private func isOut(_ says: Says) -> Bool {
        let packets = says.packets - last.packets
        if packets > 0, says.heads - last.heads > packets * 50 { return true }
        return says.carries > 5e5 && (abs(says.carries - last.carries) > last.carries / 50 || times > (says.carries > 2e6 ? 4 : 10))
    }
}

extension RTCPeerConnection {
    /// In bits a second. `least`: however little the line carries, so much is tried. The shared encoder makes no less either.
    func setBitrates(least: Double = 100_000, start: Double? = nil, most: Double?) {
        setBweMinBitrateBps(NSNumber(value: Int(least)), currentBitrateBps: start.map { NSNumber(value: Int($0)) }, maxBitrateBps: most.map { NSNumber(value: Int($0)) })
    }
}

extension RoomLine.Says {
    init(_ report: RTCStatisticsReport) {
        for stat in report.statistics.values {
            func number(_ name: String) -> Double { (stat.values[name] as? NSNumber)?.doubleValue ?? 0 }
            switch stat.type {
            case "candidate-pair": carries = max(carries, number("availableOutgoingBitrate"))
            case "outbound-rtp": (packets, heads) = (packets + number("packetsSent"), heads + number("headerBytesSent"))
            default: break
            }
        }
    }
}
