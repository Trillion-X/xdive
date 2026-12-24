import CoreGraphics
import Foundation

/// Reads an SVG path (`d`) into pieces that a mark samples. Pure: the same text always gives the same pieces.
/// Reads M m L l H h V v C c S s Q q T t A a Z z, with numbers written any legal SVG way.
enum MarkPath {
    /// Longest text read at all.
    static let maxBytes = 64 * 1024
    /// A path is drawn on a field of 100 by 100, so a larger number than this is not a drawing.
    static let farthest = 1_000_000.0

    /// One step of the pen: a new stroke, a straight line, or a cubic curve (two control points, then the end).
    enum Piece: Equatable {
        case move(CGPoint)
        case line(CGPoint)
        case curve(CGPoint, CGPoint, CGPoint)
    }

    /// The pieces of the path, or nil when the text is not a path (any broken command, number or argument).
    static func pieces(_ text: String) -> [Piece]? {
        let bytes = Array(text.utf8)
        guard !bytes.isEmpty, bytes.count <= maxBytes else { return nil }
        var reader = Reader(bytes: bytes)
        return reader.run()
    }
}

/// Walks the bytes of a path. Each command reads its own number of arguments, once for each group, and repeats while numbers follow.
private struct Reader {
    let bytes: [UInt8]
    var at = 0
    var pieces: [MarkPath.Piece] = []
    var current = CGPoint.zero
    var start = CGPoint.zero
    /// The second control point of the last cubic, and the control point of the last quadratic, for S and T.
    var lastCubic: CGPoint?
    var lastQuad: CGPoint?
    var sawMove = false

    init(bytes: [UInt8]) {
        self.bytes = bytes
    }

    mutating func run() -> [MarkPath.Piece]? {
        var command: UInt8 = 0
        var groups = 0
        while true {
            skipSeparators()
            guard at < bytes.count else { break }
            if Reader.isLetter(bytes[at]) {
                let letter = bytes[at]
                at += 1
                let upper = Reader.upper(letter)
                if command != 0, Reader.upper(command) != Reader.z, groups == 0 { return nil }
                if !sawMove, upper != Reader.m { return nil }
                command = letter
                groups = 0
                if upper == Reader.z {
                    pieces.append(.line(start))
                    current = start
                    lastCubic = nil
                    lastQuad = nil
                    command = 0
                }
                continue
            }
            // A number with no command before it, or after Z, is not a path.
            guard command != 0, Reader.upper(command) != Reader.z else { return nil }
            guard step(command, group: groups) else { return nil }
            groups += 1
        }
        if command != 0, Reader.upper(command) != Reader.z, groups == 0 { return nil }
        guard sawMove, !pieces.isEmpty else { return nil }
        return pieces
    }

    /// Reads one group of arguments for `command` and does what it says. `group` is 0 for the first group of a command.
    private mutating func step(_ command: UInt8, group: Int) -> Bool {
        let upper = Reader.upper(command)
        let relative = command >= 0x61
        var nextCubic: CGPoint?
        var nextQuad: CGPoint?
        switch upper {
        case Reader.m:
            guard let x = number(), let y = number() else { return false }
            let target = relative ? CGPoint(x: current.x + x, y: current.y + y) : CGPoint(x: x, y: y)
            if group == 0 {
                pieces.append(.move(target))
                start = target
                sawMove = true
            } else {
                pieces.append(.line(target))
            }
            current = target
        case Reader.l:
            guard let x = number(), let y = number() else { return false }
            current = relative ? CGPoint(x: current.x + x, y: current.y + y) : CGPoint(x: x, y: y)
            pieces.append(.line(current))
        case Reader.h:
            guard let x = number() else { return false }
            current = CGPoint(x: relative ? current.x + x : x, y: current.y)
            pieces.append(.line(current))
        case Reader.v:
            guard let y = number() else { return false }
            current = CGPoint(x: current.x, y: relative ? current.y + y : y)
            pieces.append(.line(current))
        case Reader.c:
            guard let a = number(), let b = number(), let c = number(), let d = number(), let e = number(), let f = number() else { return false }
            let one = relative ? current : .zero
            let control = CGPoint(x: one.x + a, y: one.y + b), second = CGPoint(x: one.x + c, y: one.y + d)
            let end = CGPoint(x: one.x + e, y: one.y + f)
            pieces.append(.curve(control, second, end))
            current = end
            nextCubic = second
        case Reader.s:
            guard let c = number(), let d = number(), let e = number(), let f = number() else { return false }
            let one = relative ? current : .zero
            let control = lastCubic.map { CGPoint(x: 2 * current.x - $0.x, y: 2 * current.y - $0.y) } ?? current
            let second = CGPoint(x: one.x + c, y: one.y + d)
            let end = CGPoint(x: one.x + e, y: one.y + f)
            pieces.append(.curve(control, second, end))
            current = end
            nextCubic = second
        case Reader.q:
            guard let a = number(), let b = number(), let c = number(), let d = number() else { return false }
            let one = relative ? current : .zero
            let control = CGPoint(x: one.x + a, y: one.y + b)
            let end = CGPoint(x: one.x + c, y: one.y + d)
            pieces.append(Reader.cubic(from: current, control: control, to: end))
            current = end
            nextQuad = control
        case Reader.t:
            guard let c = number(), let d = number() else { return false }
            let one = relative ? current : .zero
            let control = lastQuad.map { CGPoint(x: 2 * current.x - $0.x, y: 2 * current.y - $0.y) } ?? current
            let end = CGPoint(x: one.x + c, y: one.y + d)
            pieces.append(Reader.cubic(from: current, control: control, to: end))
            current = end
            nextQuad = control
        case Reader.a:
            guard let rx = number(), let ry = number(), let rotation = number(),
                  let large = flag(), let sweep = flag(), let x = number(), let y = number() else { return false }
            let end = relative ? CGPoint(x: current.x + x, y: current.y + y) : CGPoint(x: x, y: y)
            pieces.append(contentsOf: Reader.arc(from: current, rx: rx, ry: ry, degrees: rotation, large: large, sweep: sweep, to: end))
            current = end
        default:
            return false
        }
        lastCubic = nextCubic
        lastQuad = nextQuad
        return true
    }

    /// The next number, as written: an optional sign, digits, an optional fraction, an optional exponent. Nil when it is broken.
    private mutating func number() -> Double? {
        skipSeparators()
        let begin = at
        if at < bytes.count, bytes[at] == 0x2B || bytes[at] == 0x2D { at += 1 }
        var digits = 0
        while at < bytes.count, Reader.isDigit(bytes[at]) { at += 1; digits += 1 }
        if at < bytes.count, bytes[at] == 0x2E {
            at += 1
            while at < bytes.count, Reader.isDigit(bytes[at]) { at += 1; digits += 1 }
        }
        guard digits > 0 else { return nil }
        if at < bytes.count, bytes[at] == 0x65 || bytes[at] == 0x45 {
            at += 1
            if at < bytes.count, bytes[at] == 0x2B || bytes[at] == 0x2D { at += 1 }
            var exponent = 0
            while at < bytes.count, Reader.isDigit(bytes[at]) { at += 1; exponent += 1 }
            guard exponent > 0 else { return nil }
        }
        return Double(String(decoding: bytes[begin..<at], as: UTF8.self)).flatMap { abs($0) <= MarkPath.farthest ? $0 : nil }
    }

    /// An arc flag: a single `0` or `1`, which needs no separator after it.
    private mutating func flag() -> Bool? {
        skipSeparators()
        guard at < bytes.count, bytes[at] == 0x30 || bytes[at] == 0x31 else { return nil }
        at += 1
        return bytes[at - 1] == 0x31
    }

    private mutating func skipSeparators() {
        while at < bytes.count, [0x20, 0x09, 0x0A, 0x0D, 0x2C].contains(bytes[at]) { at += 1 }
    }

    static func cubic(from start: CGPoint, control: CGPoint, to end: CGPoint) -> MarkPath.Piece {
        let first = CGPoint(x: start.x + 2.0 / 3.0 * (control.x - start.x), y: start.y + 2.0 / 3.0 * (control.y - start.y))
        let second = CGPoint(x: end.x + 2.0 / 3.0 * (control.x - end.x), y: end.y + 2.0 / 3.0 * (control.y - end.y))
        return .curve(first, second, end)
    }

    /// An elliptical arc as cubic curves, from the SVG rules for endpoint arcs (the centre is found from the two ends).
    static func arc(from p0: CGPoint, rx: Double, ry: Double, degrees: Double, large: Bool, sweep: Bool, to p1: CGPoint) -> [MarkPath.Piece] {
        if p0 == p1 { return [] }
        var radiusX = abs(CGFloat(rx)), radiusY = abs(CGFloat(ry))
        if radiusX == 0 || radiusY == 0 { return [.line(p1)] }
        let angle = CGFloat(degrees) * .pi / 180
        let cosine = cos(angle), sine = sin(angle)
        let halfX = (p0.x - p1.x) / 2, halfY = (p0.y - p1.y) / 2
        let x1 = cosine * halfX + sine * halfY
        let y1 = -sine * halfX + cosine * halfY
        let lambda = x1 * x1 / (radiusX * radiusX) + y1 * y1 / (radiusY * radiusY)
        if lambda > 1 {
            radiusX *= lambda.squareRoot()
            radiusY *= lambda.squareRoot()
        }
        let numerator = radiusX * radiusX * radiusY * radiusY - radiusX * radiusX * y1 * y1 - radiusY * radiusY * x1 * x1
        let denominator = radiusX * radiusX * y1 * y1 + radiusY * radiusY * x1 * x1
        var coefficient = denominator > 0 ? max(numerator / denominator, 0).squareRoot() : 0
        if large == sweep { coefficient = -coefficient }
        let cxp = coefficient * radiusX * y1 / radiusY
        let cyp = -coefficient * radiusY * x1 / radiusX
        let cx = cosine * cxp - sine * cyp + (p0.x + p1.x) / 2
        let cy = sine * cxp + cosine * cyp + (p0.y + p1.y) / 2
        let uX = (x1 - cxp) / radiusX, uY = (y1 - cyp) / radiusY
        let vX = (-x1 - cxp) / radiusX, vY = (-y1 - cyp) / radiusY
        let start = atan2(uY, uX)
        var sweepAngle = atan2(uX * vY - uY * vX, uX * vX + uY * vY)
        if !sweep, sweepAngle > 0 { sweepAngle -= 2 * .pi }
        if sweep, sweepAngle < 0 { sweepAngle += 2 * .pi }
        let parts = max(1, Int((abs(sweepAngle) / (.pi / 2)).rounded(.up)))
        let step = sweepAngle / CGFloat(parts)
        func point(_ t: CGFloat) -> CGPoint {
            CGPoint(x: cx + radiusX * cosine * cos(t) - radiusY * sine * sin(t), y: cy + radiusX * sine * cos(t) + radiusY * cosine * sin(t))
        }
        func tangent(_ t: CGFloat) -> CGPoint {
            CGPoint(x: -radiusX * cosine * sin(t) - radiusY * sine * cos(t), y: -radiusX * sine * sin(t) + radiusY * cosine * cos(t))
        }
        let weight = 4.0 / 3.0 * tan(step / 4)
        var out: [MarkPath.Piece] = []
        for part in 0..<parts {
            let t1 = start + step * CGFloat(part), t2 = t1 + step
            let a = point(t1), b = point(t2)
            let ta = tangent(t1), tb = tangent(t2)
            let first = CGPoint(x: a.x + weight * ta.x, y: a.y + weight * ta.y)
            let second = CGPoint(x: b.x - weight * tb.x, y: b.y - weight * tb.y)
            out.append(.curve(first, second, part == parts - 1 ? p1 : b))
        }
        return out
    }

    static func isLetter(_ byte: UInt8) -> Bool {
        (byte >= 0x41 && byte <= 0x5A) || (byte >= 0x61 && byte <= 0x7A)
    }

    static func isDigit(_ byte: UInt8) -> Bool {
        byte >= 0x30 && byte <= 0x39
    }

    static func upper(_ byte: UInt8) -> UInt8 {
        byte >= 0x61 ? byte - 0x20 : byte
    }

    static let m = UInt8(ascii: "M"), l = UInt8(ascii: "L"), h = UInt8(ascii: "H"), v = UInt8(ascii: "V")
    static let c = UInt8(ascii: "C"), s = UInt8(ascii: "S"), q = UInt8(ascii: "Q"), t = UInt8(ascii: "T")
    static let a = UInt8(ascii: "A"), z = UInt8(ascii: "Z")
}
