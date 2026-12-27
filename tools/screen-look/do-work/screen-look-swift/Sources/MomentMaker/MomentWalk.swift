import Foundation

/// The keys the maker listens to. The view turns a real key press into one of these, so all of it can be tried without a window.
public enum MomentKey: Equatable, Sendable {
    case up, down, left, right, take, escape, tab
}

/// Where the keyboard goes next among things that stand in lines.
enum MomentWalk {
    /// `lines`: the ids, line by line. Nil means the field above them, which is also where going up from the first line leads.
    static func next(_ key: MomentKey, from here: String?, lines: [[String]]) -> String? {
        let lines = lines.filter { !$0.isEmpty }
        guard let here, let line = lines.firstIndex(where: { $0.contains(here) }), let place = lines[line].firstIndex(of: here) else {
            return key == .down ? lines.first?.first : nil
        }
        switch key {
        case .up: return line == 0 ? nil : lines[line - 1][min(place, lines[line - 1].count - 1)]
        case .down: return line == lines.count - 1 ? here : lines[line + 1][min(place, lines[line + 1].count - 1)]
        case .left, .right:
            let all = lines.flatMap { $0 }
            let at = all.firstIndex(of: here)! + (key == .left ? -1 : 1)
            return all.indices.contains(at) ? all[at] : here
        default: return here
        }
    }

    static func lines<Thing>(of things: [Thing], across: Int) -> [[Thing]] {
        stride(from: 0, to: things.count, by: max(1, across)).map { Array(things[$0..<min($0 + max(1, across), things.count)]) }
    }
}

/// A slider's place, from 0 to 1, for a value and back. When the most is far more than the least, equal steps on the
/// slider multiply: one, two, five, twenty and four hundred each get their share of the way.
struct MomentScale: Equatable {
    var least: Double
    var most: Double
    var whole: Bool

    init(least: Double, most: Double) {
        self.least = least
        self.most = max(most, least)
        whole = least.rounded() == least && most.rounded() == most && most - least > 1
    }

    private var multiplies: Bool { least > 0 && most / least >= 30 }

    func place(of value: Double) -> Double {
        guard most > least else { return 0 }
        let value = min(most, max(least, value))
        return multiplies ? log(value / least) / log(most / least) : (value - least) / (most - least)
    }

    func value(at place: Double) -> Double {
        let place = min(1, max(0, place))
        let value = multiplies ? least * pow(most / least, place) : least + (most - least) * place
        return whole ? value.rounded() : (value * 100).rounded() / 100
    }
}

/// The wheel: which tile the pointer moves towards. The first one is straight up, the others follow clockwise.
enum MomentWheelMath {
    /// Where the wheel's middle goes: on the pointer, or as near to it as leaves all of the wheel on the screen.
    static func middle(for pointer: CGPoint, on screen: CGRect, half: Double) -> CGPoint {
        func inside(_ at: Double, _ least: Double, _ most: Double) -> Double {
            most - least < 2 * half ? (least + most) / 2 : min(most - half, max(least + half, at))
        }
        return CGPoint(x: inside(pointer.x, screen.minX, screen.maxX), y: inside(pointer.y, screen.minY, screen.maxY))
    }

    static func pointed(_ offset: CGSize, count: Int, middle: Double) -> Int? {
        guard count > 0, hypot(offset.width, offset.height) > middle else { return nil }
        let step = 2 * Double.pi / Double(count)
        let turn = atan2(offset.width, -offset.height)
        return Int(((turn < 0 ? turn + 2 * .pi : turn) / step).rounded()) % count
    }

    static func place(_ index: Int, count: Int, reach: Double) -> CGSize {
        let turn = 2 * Double.pi * Double(index) / Double(max(1, count))
        return CGSize(width: sin(turn) * reach, height: -cos(turn) * reach)
    }
}
