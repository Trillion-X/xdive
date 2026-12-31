import AppKit
import ApplicationServices
import ScreenCaptureKit
import Vision
import XdiveCore

/// What somebody circled: where it is, and what its program, or else the words in it, say it is.
public struct HandThing: Equatable, Sendable {
    public var rect: CGRect
    /// Everything inside that has a name, as it stands on the screen.
    public var names: [String] = []
    /// What kind of thing it is, when it is one: "button".
    public var kind = ""
    public var app = ""
    /// What lies beside it, as far as its program says. Its name hides as little of that as it can.
    var beside: [CGRect] = []

    /// What to call it: one name, or two. Empty when that would say nothing.
    public var name: String {
        guard names.count <= 2, names.allSatisfy({ $0.count <= Self.longest || names.count == 1 }) else { return "" }
        return names.map { $0.count > Self.longest ? $0.prefix(Self.longest).trimmingCharacters(in: .whitespaces) + "…" : $0 }.joined(separator: " and ")
    }

    /// The same for an AI: `“Send” (button) in Mail`.
    var told: String {
        let place = Self.plain(app), said = Self.plain(String(names.joined(separator: " · ").prefix(Self.mostTold)))
        if said.isEmpty { return "a part of " + (place.isEmpty ? "the screen" : place) }
        return "“\(said)”" + (kind.isEmpty ? "" : " (\(kind))") + (place.isEmpty ? "" : " in \(place)")
    }

    /// Words from a screen can't pass for more than that: nothing hidden in them, and none of the signs that stand round them.
    static func plain(_ words: String) -> String {
        let shown = words.precomposedStringWithCanonicalMapping.unicodeScalars.filter { ![.control, .format].contains($0.properties.generalCategory) }
        return String(String(String.UnicodeScalarView(shown)).map { signs[$0] ?? $0 })
    }
    private static let signs: [Character: Character] = ["“": "'", "”": "'", "„": "'", "‟": "'", "«": "'", "»": "'", "\"": "'", "[": "(", "]": ")"]

    private static let longest = 40
    private static let mostTold = 600
}

public extension HandThing {
    /// Something with a name, for a picture.
    init(rect: CGRect, names: [String]) { self.init(rect: rect, names: names, kind: "") }
}

/// Reads what lies inside a loop, and takes a picture of it. Neither runs on the main thread. It never looks into a password
/// field, and without permission it finds nothing instead of asking for it.
enum HandSight {
    /// One thing inside a loop.
    struct Found: Equatable {
        var frame: CGRect
        var names: [String]
        var kind = ""
    }

    struct Picture: @unchecked Sendable {
        var image: CGImage
        /// The part of the screens it shows.
        var area: CGRect
    }

    /// The program whose window lies under a loop, which may be xdive. What lies clear over a whole screen is not meant.
    static func program(under loop: CGRect) -> pid_t? {
        let middle = CGPoint(x: loop.midX, y: loop.midY)
        guard let screen = Displays.containing(middle) else { return nil }
        let display = CGRect(x: screen.x, y: screen.y, width: screen.widthPt, height: screen.heightPt)
        return program(at: middle, of: AXSearch.screenWindows(display: display), on: display)
    }

    static func program(at point: CGPoint, of windows: [ScreenWindow], on display: CGRect) -> pid_t? {
        windows.first { $0.alpha > 0 && !ScreenParts.isOverlay($0, display: display) && $0.frame.contains(point) }?.pid
    }

    /// Asks the program what is there, at points inside the loop, the middle first. A point on something it knows is not asked again.
    static func thing(in loop: CGRect, of pid: pid_t) -> HandThing {
        let program = AXNode.application(pid: pid), end = Date().addingTimeInterval(longest)
        AXUIElementSetMessagingTimeout(program.element, 0.1)
        var found: [Found] = []
        for point in points(in: loop) where Date() < end && !found.contains(where: { $0.frame.contains(point) }) {
            if let one = biggest(from: program.element(at: point), in: loop) { found.append(one) }
        }
        var thing = meant(loop, found)
        thing.app = NSRunningApplication(processIdentifier: pid)?.localizedName ?? ""
        if !thing.name.isEmpty { thing.beside = beside(thing.rect) { program.element(at: $0)?.facts()?.frame } }
        return thing
    }

    /// What lies under a point: the smallest thing there that says what it is, or a picture. Without one, what is in the part round it.
    static func thing(at point: CGPoint, or part: CGRect, of pid: pid_t) -> HandThing {
        let program = AXNode.application(pid: pid)
        AXUIElementSetMessagingTimeout(program.element, 0.1)
        var node = program.element(at: point)
        for _ in 0 ..< 12 {
            guard let one = node, let facts = one.facts(), !ElementContext.isSecure(role: facts.role, subrole: facts.subrole), let frame = facts.frame,
                  frame.width <= part.width * mostParts, frame.height <= part.height * mostParts else { break }
            if case let names = [name(one, facts)].compactMap({ $0 }), !names.isEmpty || facts.role == kAXImageRole {
                return HandThing(rect: frame, names: names, kind: kind(facts), app: NSRunningApplication(processIdentifier: pid)?.localizedName ?? "")
            }
            node = one.parent
        }
        return thing(in: part, of: pid)
    }

    /// Of all that is on a screen, the thing to show circling on: it says in a few words what it is, a hand can go round it, and it is the
    /// biggest near the middle.
    static func best(of all: [HandThing], on screen: CGRect) -> HandThing? {
        func far(_ one: HandThing) -> CGFloat {
            hypot((one.rect.midX - screen.midX) / screen.width, (one.rect.midY - screen.midY) / screen.height) - min(one.rect.width * one.rect.height, 20_000) / 20_000 * 0.15
        }
        return all.filter { one in
            screen.contains(one.rect) && one.name.count > 1 && (36 ... 460).contains(one.rect.width) && (16 ... 240).contains(one.rect.height)
        }.min { far($0) < far($1) }
    }

    /// Asks at two points on each side of it, where its name could go.
    static func beside(_ rect: CGRect, longest: TimeInterval = 0.1, what: (CGPoint) -> CGRect?) -> [CGRect] {
        let end = Date().addingTimeInterval(longest), away: [CGFloat] = [24, 64]
        let points = away.flatMap { [CGPoint(x: rect.maxX + $0, y: rect.midY), CGPoint(x: rect.minX - $0, y: rect.midY)] }
            + [-24, 24].flatMap { [CGPoint(x: rect.midX + $0, y: rect.maxY + 24), CGPoint(x: rect.midX + $0, y: rect.minY - 24)] }
        var found: [CGRect] = []
        for point in points where Date() < end && !found.contains(where: { $0.contains(point) }) {
            if let one = what(point), !one.contains(rect) { found.append(one) }
        }
        return found
    }

    /// What a loop means, of what is inside it. Something small in a big loop is not it: then the whole loop is, with what it says.
    static func meant(_ loop: CGRect, _ found: [Found]) -> HandThing {
        // What lies in something else that was found goes with that. Of two in the same place the first one counts.
        let outer = found.indices.filter { one in
            !found.indices.contains { other in
                other != one && found[other].frame.contains(found[one].frame) && (other < one || !found[one].frame.contains(found[other].frame))
            }
        }.map { found[$0] }
        let rect = outer.reduce(CGRect.null) { $0.union($1.frame) }
        var names: [String] = []
        for name in outer.sorted(by: { ($0.frame.minY, $0.frame.minX) < ($1.frame.minY, $1.frame.minX) }).flatMap(\.names) where !names.contains(name) { names.append(name) }
        let isIt = !rect.isNull && rect.width * rect.height >= loop.width * loop.height * leastPart
        return HandThing(rect: isIt ? rect : loop, names: names, kind: isIt && outer.count == 1 ? outer[0].kind : "")
    }

    private static func points(in loop: CGRect) -> [CGPoint] {
        let steps: [CGFloat] = [0, -0.2, 0.2, -0.35, 0.35]
        let all: [CGPoint] = steps.flatMap { y in steps.map { x in CGPoint(x: x, y: y) } }
        return all.sorted { hypot($0.x, $0.y) < hypot($1.x, $1.y) }.map { CGPoint(x: loop.midX + loop.width * $0.x, y: loop.midY + loop.height * $0.y) }
    }

    /// From what lies at a point up to the biggest thing round it that is still inside the loop.
    private static func biggest(from node: AXNode?, in loop: CGRect) -> Found? {
        var node = node, best: Found?
        for _ in 0 ..< 12 {
            guard let one = node, let facts = one.facts(), !ElementContext.isSecure(role: facts.role, subrole: facts.subrole),
                  let frame = facts.frame, isInside(frame, loop) else { break }
            var next = Found(frame: frame, names: best?.names ?? [], kind: best?.kind ?? "")
            if let name = name(one, facts) {
                next = Found(frame: frame, names: [name], kind: kind(facts))
            } else if facts.children.count > 1 {
                next = Found(frame: frame, names: names(in: facts.children))
            }
            best = next
            node = one.parent
        }
        return best
    }

    /// Most of it is inside. A hand cuts a corner off.
    private static func isInside(_ frame: CGRect, _ loop: CGRect) -> Bool {
        let both = frame.intersection(loop)
        return !both.isNull && frame.width > 1 && frame.height > 1 && both.width * both.height >= frame.width * frame.height * mostlyInside
    }

    /// The names of what is in there, not deeper than the first name on each way.
    private static func names(in nodes: [AXNode]) -> [String] {
        var next = nodes, names: [String] = [], looked = 0
        while !next.isEmpty, names.count < 12, looked < 80 {
            let one = next.removeFirst()
            looked += 1
            guard let facts = one.facts(), !ElementContext.isSecure(role: facts.role, subrole: facts.subrole) else { continue }
            if let name = name(one, facts) { if !names.contains(name) { names.append(name) } } else { next = facts.children + next }
        }
        return names
    }

    /// In the words macOS has for it. That words are text says nothing.
    private static func kind(_ facts: NodeFacts<AXNode>) -> String {
        guard facts.role != kAXStaticTextRole else { return "" }
        return NSAccessibility.Role(rawValue: facts.role).description(with: facts.subrole.isEmpty ? nil : .init(rawValue: facts.subrole)) ?? ""
    }

    private static func name(_ node: AXNode, _ facts: NodeFacts<AXNode>) -> String? {
        let said = [facts.title, facts.label].first { !$0.isEmpty }
            ?? (AXNode.textRoles.contains(facts.role) || facts.role == kAXStaticTextRole ? node.says(atMost: 400) : "")
        let name = (said.isEmpty ? facts.placeholder : said).split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return name.isEmpty ? nil : name
    }

    // MARK: A picture of it

    /// The loop and what is round it, as you see it: nothing of xdive's, and passwords black. Nil when it may not be taken, or when
    /// it can't be known whether a password shows.
    static func picture(around loop: CGRect, of pid: pid_t?, finest: CGFloat = 1600) async -> Picture? {
        guard CGPreflightScreenCaptureAccess(), let screen = Displays.containing(CGPoint(x: loop.midX, y: loop.midY)),
              case .mask(let focused) = SecureFieldMask.shared.verdict(.screen(front: pid)) else { return nil }
        let bounds = CGRect(x: screen.x, y: screen.y, width: screen.widthPt, height: screen.heightPt)
        let area = loop.insetBy(dx: -max(air, loop.width * airPart), dy: -max(air, loop.height * airPart)).intersection(bounds).integral
        let secret = focused + (pid.map { SecureFieldMask.scanSecure(pid: $0).rects } ?? [])
        let asked = DispatchTime.now().uptimeNanoseconds
        guard !area.isEmpty, let content = try? await ScreenCapturer.screenContent(onScreenOnly: true),
              let display = content.displays.first(where: { $0.displayID == screen.id }) else { return nil }
        let filter = ScreenCapturer.displayFilter(display, content: content, includeOwn: false, me: getpid())
        func excludesScreens() -> Bool {
            OwnWindows.screensCaptureProtection().ids.isSubset(of: filter.protectedOwnWindows)
        }
        guard excludesScreens() else { return nil }
        let scale = min(screen.scale, finest / max(area.width, area.height)), config = SCStreamConfiguration()
        config.sourceRect = area.offsetBy(dx: -bounds.minX, dy: -bounds.minY)
        config.width = Int(area.width * scale)
        config.height = Int(area.height * scale)
        config.showsCursor = false
        guard let image = try? await SCScreenshotManager.captureImage(contentFilter: filter.filter, configuration: config) else { return nil }
        let shown = DisplayGeometry(id: screen.id, x: area.minX, y: area.minY, widthPt: area.width, heightPt: area.height, scale: scale)
        let safe = ScreenCapturer.redacted(CIImage(cgImage: image), fields: secret, width: image.width, height: image.height, area: shown)
        guard let image = CIContext().createCGImage(safe, from: safe.extent) else { return nil }
        return OwnWindows.publishScreenCapture(at: asked, allowed: excludesScreens) {
            Picture(image: image, area: area)
        }
    }

    /// The words in a part of a picture, for what no program names: a photo, a video, a drawing.
    static func words(in part: CGRect, of picture: Picture) -> String? {
        let scale = CGFloat(picture.image.width) / picture.area.width
        let pixels = part.offsetBy(dx: -picture.area.minX, dy: -picture.area.minY).applying(.init(scaleX: scale, y: scale))
        guard let cut = picture.image.cropping(to: pixels) else { return nil }
        let ask = VNRecognizeTextRequest()
        ask.automaticallyDetectsLanguage = true
        try? VNImageRequestHandler(cgImage: cut).perform([ask])
        let words = (ask.results ?? []).compactMap { $0.topCandidates(1).first?.string }.joined(separator: " ")
        return words.isEmpty ? nil : words
    }

    /// The picture as a file for an AI, with your loop on it.
    static func file(_ picture: Picture, loop: [CGPoint], colour: CGColor, _ ink: (width: CGFloat, casing: CGFloat)) -> Data? {
        let (width, height) = (picture.image.width, picture.image.height), scale = CGFloat(width) / picture.area.width
        guard let page = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                   bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        page.draw(picture.image, in: CGRect(x: 0, y: 0, width: width, height: height))
        page.translateBy(x: 0, y: CGFloat(height))
        page.scaleBy(x: scale, y: -scale)
        page.translateBy(x: -picture.area.minX, y: -picture.area.minY)
        page.setLineJoin(.round)
        for (colour, width) in [(CGColor(gray: 1, alpha: 0.92), ink.width + ink.casing * 2), (colour, ink.width)] {
            page.addLines(between: loop)
            page.closePath()
            page.setStrokeColor(colour)
            page.setLineWidth(width)
            page.strokePath()
        }
        return page.makeImage().flatMap { ScreenCapturer.jpeg($0, quality: 0.85) }
    }

    /// Something this many times as wide or as high as the part you mean is a page, not a thing on it.
    private static let mostParts: CGFloat = 5
    /// How long a program is asked, in seconds.
    private static let longest = 0.25
    private static let mostlyInside = 0.6
    /// How much of the loop's box a thing fills at least.
    private static let leastPart = 0.05
    /// What a picture shows round the loop: so many points at least, or a part of its size.
    private static let air: CGFloat = 60
    private static let airPart: CGFloat = 0.35
}
