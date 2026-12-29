import CoreGraphics
import Foundation
import ImageIO

/// The three cursors with a painted face inside: `orange`, `pink` and `blue`. Their pictures lie on one sheet (`faces/faces.webp`), and
/// `faces/faces.json` says where each lies, where the tip is, and where the eyes may look. They are drawn with Core Graphics from a
/// picture halved as often as needed, so a small one stays as clean as a big one.
public final class CursorFaces: @unchecked Sendable {
    public enum Who: String, CaseIterable, Sendable { case orange, pink, blue }
    public enum Mood: String, CaseIterable, Sendable { case open, shut, wide, laugh }

    /// One of them at one moment.
    public struct Pose: Equatable, Sendable {
        public var who: Who
        /// Where the tip is, in points.
        public var tip: CGPoint
        /// From the tip to between the feet, in points.
        public var tall: CGFloat
        /// Radians, clockwise, from how it is painted: tip up and to the left, face level.
        public var turn = 0.0
        /// How far the feet stay behind to the side, as rubber does: 0.1 is a tenth of `tall` at the feet.
        public var bend = 0.0
        /// How wide and how long it is, against how it is painted.
        public var across = 1.0, along = 1.0
        /// How much of each mood lies over the open face, 0 to 1.
        public var shut = 0.0, wide = 0.0, laugh = 0.0
        /// Where the eyes look on the screen: -1 to 1 across and down.
        public var gaze = CGVector.zero
        public var alpha = 1.0

        public init(who: Who, tip: CGPoint, tall: CGFloat) { (self.who, self.tip, self.tall) = (who, tip, tall) }
    }

    public static let shared = CursorFaces(XdiveRoomKitResources.url("faces"))

    private struct File: Decodable {
        struct Cell: Decodable { let `in`: [Double]; let at: [Double]?; let size: [Double]? }
        struct Eye: Decodable { let at, look, hole: [Double]; let iris: Cell }
        struct Mood: Decodable { let face: Cell; let holes: Cell?; let eyes: [Eye]? }
        struct One: Decodable { let tip: [Double]; let feet: [[Double]]; let moods: [String: Mood]; let wears: Cell? }
        let canvas, scale: Double
        let who: [String: One]
    }

    private let file: File?
    private let sheet: CGImage?
    private let lock = NSLock()
    /// Each picture once at full size, and smaller by halves as they are asked for.
    private var halves: [String: [CGImage]] = [:]

    init(_ folder: URL?) {
        let data = folder.flatMap { try? Data(contentsOf: $0.appendingPathComponent("faces.json")) }
        file = data.flatMap { try? JSONDecoder().decode(File.self, from: $0) }
        sheet = folder.flatMap { CGImageSourceCreateWithURL($0.appendingPathComponent("faces.webp") as CFURL, nil) }
            .flatMap { CGImageSourceCreateImageAtIndex($0, 0, nil) }
    }

    public var isReady: Bool { file != nil && sheet != nil }

    /// Every picture there is, by name, so that each can be checked.
    public var pictures: [String] {
        var names: [String] = []
        for (who, one) in file?.who ?? [:] {
            for (mood, m) in one.moods {
                names.append("\(who)-\(mood)")
                if m.holes != nil { names.append("\(who)-\(mood)-holes") }
                for index in (m.eyes ?? []).indices { names.append("\(who)-\(mood)-iris-\(index)") }
            }
            if one.wears != nil { names.append("\(who)-wears") }
        }
        return names.sorted()
    }

    /// One picture as it lies on the sheet.
    public func picture(_ name: String) -> CGImage? { image(name, level: 0) }

    /// What `who` wears: only blue has its sunglasses on.
    public func wears(_ who: Who) -> Bool { file?.who[who.rawValue]?.wears != nil }

    /// Where the tip is on the canvas.
    public func tip(of who: Who) -> CGPoint { file?.who[who.rawValue].map { CGPoint(x: $0.tip[0], y: $0.tip[1]) } ?? .zero }

    /// Unit vector in screen space along the cursor's pointing axis (from between its feet to its tip) as drawn by `placement(pose)`.
    public func tipDirection(_ pose: Pose) -> CGVector {
        guard let one = file?.who[pose.who.rawValue], one.feet.count == 2 else { return CGVector(dx: 0, dy: -1) }
        let t = placement(pose)
        let tip = CGPoint(x: one.tip[0], y: one.tip[1]).applying(t)
        let feet = CGPoint(x: (one.feet[0][0] + one.feet[1][0]) / 2, y: (one.feet[0][1] + one.feet[1][1]) / 2).applying(t)
        let dx = tip.x - feet.x, dy = tip.y - feet.y, len = max(hypot(dx, dy), 1e-6)
        return CGVector(dx: dx / len, dy: dy / len)
    }

    /// From the canvas, in its units, to the points where `pose` puts it. The tip stays where the pose wants it, whatever else changes.
    public func placement(_ pose: Pose) -> CGAffineTransform {
        guard let one = file?.who[pose.who.rawValue], one.feet.count == 2 else { return .identity }
        let tip = CGPoint(x: one.tip[0], y: one.tip[1])
        let feet = CGPoint(x: (one.feet[0][0] + one.feet[1][0]) / 2 - tip.x, y: (one.feet[0][1] + one.feet[1][1]) / 2 - tip.y)
        let long = max(hypot(feet.x, feet.y), 1), down = CGVector(dx: feet.x / long, dy: feet.y / long)
        // Its own way: y from the tip to the feet, x to the right of where it points.
        let own = CGAffineTransform(a: down.dy, b: -down.dx, c: down.dx, d: down.dy, tx: 0, ty: 0)
        let rubber = CGAffineTransform(a: pose.across, b: 0, c: -pose.across * pose.bend, d: pose.along, tx: 0, ty: 0)
        return CGAffineTransform(translationX: -tip.x, y: -tip.y)
            .concatenating(own.inverted()).concatenating(rubber).concatenating(own)
            .concatenating(CGAffineTransform(scaleX: pose.tall / long, y: pose.tall / long))
            .concatenating(CGAffineTransform(rotationAngle: pose.turn))
            .concatenating(CGAffineTransform(translationX: pose.tip.x, y: pose.tip.y))
    }

    /// Where the middle of each iris is, and the opening it stays in, on the canvas. `gaze` is on the screen, `turn` how the face is turned.
    public func eyes(of who: Who, _ mood: Mood, gaze: CGVector, turn: Double = 0) -> [(iris: CGPoint, hole: CGRect)] {
        guard let eyes = file?.who[who.rawValue]?.moods[mood.rawValue]?.eyes else { return [] }
        var x = gaze.dx * cos(turn) + gaze.dy * sin(turn), y = gaze.dy * cos(turn) - gaze.dx * sin(turn)
        let far = hypot(x, y)
        if far > 1 { (x, y) = (x / far, y / far) }
        let much = mood == .open ? 1 : 0.62
        return eyes.map { eye in
            (CGPoint(x: eye.at[0] + x * eye.look[0] * much, y: eye.at[1] + y * eye.look[1] * much),
             CGRect(x: eye.hole[0], y: eye.hole[1], width: eye.hole[2] - eye.hole[0], height: eye.hole[3] - eye.hole[1]))
        }
    }

    /// Draws `pose` into a context whose y goes down, as in SwiftUI's `Canvas`.
    public func draw(_ pose: Pose, in cg: CGContext) {
        guard let file, let one = file.who[pose.who.rawValue], pose.alpha > 0.004, pose.tall > 0.5 else { return }
        let place = placement(pose), onDevice = place.concatenating(cg.userSpaceToDeviceSpaceTransform)
        let pixels = sqrt(abs(onDevice.a * onDevice.d - onDevice.b * onDevice.c)) / file.scale
        // Keep 1x-2x mipmap headroom so small cursors filter cleanly without odd-size truncation drift or Lanczos ringing.
        let level = max(0, Int(log2(max(1 / max(pixels, 1e-6), 1)).rounded(.down)) - 1)
        cg.saveGState()
        defer { cg.restoreGState() }
        cg.concatenate(place)
        cg.interpolationQuality = level > 0 ? .low : .high
        let fades = pose.alpha < 0.999
        if fades {
            cg.setAlpha(pose.alpha)
            cg.beginTransparencyLayer(auxiliaryInfo: nil)
        }
        func put(_ mood: Mood, _ much: Double) {
            guard much >= 0.02, let m = one.moods[mood.rawValue] else { return }
            let name = "\(pose.who.rawValue)-\(mood.rawValue)"
            let blends = much < 0.999
            if blends {
                cg.setAlpha(min(much, 1))
                cg.beginTransparencyLayer(auxiliaryInfo: nil)
            }
            lay(name, m.face, level: level, in: cg)
            if let holes = m.holes, let at = holes.at, let mask = image("\(name)-holes", level: level) {
                cg.saveGState()
                flipped(CGRect(x: at[0], y: at[1], width: at[2], height: at[3]), in: cg) { cg.clip(to: $0, mask: mask) }
                for (index, eye) in eyes(of: pose.who, mood, gaze: pose.gaze, turn: pose.turn).enumerated() {
                    guard let iris = m.eyes?[index].iris, let size = iris.size else { continue }
                    lay("\(name)-iris-\(index)", iris, at: CGRect(x: eye.iris.x - size[0] / 2, y: eye.iris.y - size[1] / 2, width: size[0], height: size[1]), level: level, in: cg)
                }
                cg.restoreGState()
            }
            if blends { cg.endTransparencyLayer() }
        }
        put(.open, 1)
        put(.wide, (pose.wide - pose.laugh) * 1.4 - 0.2)
        put(.laugh, pose.laugh * 1.4 - 0.2)
        if pose.wide < 0.4, pose.laugh < 0.4 { put(.shut, pose.shut * 1.4 - 0.2) }
        cg.setAlpha(1)
        if let wears = one.wears { lay("\(pose.who.rawValue)-wears", wears, level: level, in: cg) }
        if fades { cg.endTransparencyLayer() }
    }

    // MARK: Pictures

    private func lay(_ name: String, _ cell: File.Cell, at place: CGRect? = nil, level: Int, in cg: CGContext) {
        guard let rect = place ?? cell.at.map({ CGRect(x: $0[0], y: $0[1], width: $0[2], height: $0[3]) }), let image = image(name, level: level) else { return }
        flipped(rect, in: cg) { cg.draw(image, in: $0) }
    }

    /// Core Graphics lays a picture with its first row at the bottom. Here y goes down, so it is turned over for that.
    private func flipped(_ rect: CGRect, in cg: CGContext, _ does: (CGRect) -> Void) {
        let over = CGAffineTransform(translationX: rect.minX, y: rect.maxY).scaledBy(x: 1, y: -1)
        cg.concatenate(over)
        does(CGRect(origin: .zero, size: rect.size))
        cg.concatenate(over.inverted())
    }

    private func cell(_ name: String) -> File.Cell? {
        guard let file else { return nil }
        let parts = name.split(separator: "-").map(String.init)
        guard parts.count >= 2, let one = file.who[parts[0]] else { return nil }
        if parts[1] == "wears" { return one.wears }
        guard let mood = one.moods[parts[1]] else { return nil }
        if parts.count == 2 { return mood.face }
        if parts[2] == "holes" { return mood.holes }
        return parts.count == 4 ? Int(parts[3]).flatMap { mood.eyes?.indices.contains($0) == true ? mood.eyes?[$0].iris : nil } : nil
    }

    /// The picture `name`, halved `level` times. Each half is made from the one before it, so nothing is lost on the way down. The holes
    /// become a grey mask, as Core Graphics wants one.
    private func image(_ name: String, level: Int) -> CGImage? {
        lock.lock()
        defer { lock.unlock() }
        if halves[name] == nil {
            guard let sheet, let rect = cell(name)?.in, rect.count == 4,
                  let first = sheet.cropping(to: CGRect(x: rect[0], y: rect[1], width: rect[2], height: rect[3])) else { return nil }
            halves[name] = [name.hasSuffix("-holes") ? (Self.mask(first) ?? first) : (Self.premultiplied(first) ?? first)]
        }
        while let last = halves[name]?.last, halves[name]!.count <= level, last.width > 2, last.height > 2 {
            guard let half = Self.half(last, isMask: name.hasSuffix("-holes")) else { break }
            halves[name]!.append(half)
        }
        return halves[name].map { $0[min(level, $0.count - 1)] }
    }

    /// Premultiplies decoded straight-alpha cells once in sRGB so scaling never produces dark or bright edge fringes.
    private static func premultiplied(_ image: CGImage) -> CGImage? {
        guard let context = CGContext(data: nil, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        return context.makeImage()
    }

    private static func half(_ image: CGImage, isMask: Bool) -> CGImage? {
        let wide = max(image.width / 2, 1), high = max(image.height / 2, 1)
        let context = isMask
            ? CGContext(data: nil, width: wide, height: high, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue)
            : CGContext(data: nil, width: wide, height: high, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        guard let context else { return nil }
        context.interpolationQuality = .medium
        context.draw(image, in: CGRect(x: 0, y: 0, width: wide, height: high))
        return context.makeImage()
    }

    /// White where the eyes show, black elsewhere.
    private static func mask(_ image: CGImage) -> CGImage? {
        guard let context = CGContext(data: nil, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return nil }
        context.setFillColor(gray: 0, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: image.width, height: image.height))
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        return context.makeImage()
    }
}
