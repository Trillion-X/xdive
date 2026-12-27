import AppKit
import ApplicationServices
import Foundation
import ScreenLookMacChrome
import XdiveCore

/// A `mark.show` mark as the app reads it before the answer: what it spans and what it stands on.
struct MarkRequest {
    var mark: MarkWire
    var by: String
    var at: [MarkSpotSource]
    var to: MarkSpotSource?
}

/// A spot as this app reads it: its rectangle in the points all screens share, and the thing it is on, when it is on one.
struct MarkSpotSource {
    var rect: CGRect
    var thing: MarkThing
    /// Only these words of the thing's text are meant.
    var words: String?
}

enum MarkThing {
    /// Nothing to follow: the rectangle stands still.
    case none
    /// The thing, and its frame when the table was made.
    case node(AXNode, listed: CGRect)
    /// The table or the number names nothing.
    case missing
}

/// What one spot checks out as before the answer: where it is, and how it is looked at again; or why it is refused.
enum MarkSpotCheck {
    case ok(CGRect, (@Sendable () -> MarkPlace)?)
    case refused(String)
}

/// What a mark's spots look at on the screen. The windows are read once for all the marks of one look, not once for each.
final class MarkSight: @unchecked Sendable {
    /// Windows read this recently serve every mark of one look: a look asks the marks one after another, within milliseconds.
    private static let windowsAge = 0.05
    private let lock = NSLock()
    private var read: (at: Double, windows: [ScreenWindow])?
    /// Every display, in the points all screens share.
    let displays: [CGRect]

    init(displays: [CGRect] = Displays.all().map { CGRect(x: $0.x, y: $0.y, width: $0.widthPt, height: $0.heightPt) }) {
        self.displays = displays
    }

    /// True when a window of another program lies over `point`: the first window there, of those that are not xDive's own and
    /// not a see-through overlay, belongs to a program other than `owner`. Nothing is covered without an owner.
    func covered(_ point: CGPoint, owner: pid_t?) -> Bool {
        guard let owner else { return false }
        let me = getpid()
        let everything = displays.reduce(CGRect.null) { $0.union($1) }
        let top = windows(everything).first {
            $0.pid != me && $0.alpha > 0 && !ScreenParts.isOverlay($0, display: everything) && $0.frame.contains(point)
        }
        return top.map { $0.pid != owner } ?? false
    }

    func tracked(_ rect: CGRect, covered: Bool, fields: [CGRect]) -> MarkPlace {
        let middle = CGPoint(x: rect.midX, y: rect.midY)
        return covered || !onDisplay(middle) || SecureFields.covers(rect, fields: fields) ? .hidden : .at(rect)
    }

    private var fieldsByOwner: [pid_t: (Double, [CGRect])] = [:]

    func fields(of pid: pid_t) -> [CGRect] {
        lock.lock()
        defer { lock.unlock() }
        let now = CFAbsoluteTimeGetCurrent()
        if let (at, fields) = fieldsByOwner[pid], now - at < Self.windowsAge { return fields }
        let fields = SecureFields.rects(pid: pid)
        fieldsByOwner[pid] = (now, fields)
        return fields
    }

    func onDisplay(_ point: CGPoint) -> Bool {
        displays.contains { $0.contains(point) }
    }

    private func windows(_ display: CGRect) -> [ScreenWindow] {
        lock.lock()
        defer { lock.unlock() }
        let now = CFAbsoluteTimeGetCurrent()
        if let read, now - read.at < Self.windowsAge { return read.windows }
        let found = AXSearch.screenWindows(display: display)
        read = (now, found)
        return found
    }

    /// The part of `frame` that `rect` is, as shares of it (0...1 each).
    static func share(of rect: CGRect, in frame: CGRect) -> CGRect {
        guard frame.width > 0, frame.height > 0 else { return whole }
        return CGRect(x: (rect.minX - frame.minX) / frame.width, y: (rect.minY - frame.minY) / frame.height,
                      width: rect.width / frame.width, height: rect.height / frame.height)
    }

    /// The rectangle that `share` is in `frame`.
    static func rect(_ share: CGRect, in frame: CGRect) -> CGRect {
        CGRect(x: frame.minX + share.minX * frame.width, y: frame.minY + share.minY * frame.height,
               width: share.width * frame.width, height: share.height * frame.height)
    }

    /// The whole of a frame, as a share.
    static let whole = CGRect(x: 0, y: 0, width: 1, height: 1)

    /// A frame from the four numbers of an element's frame: x, y, width, height.
    static func frame(_ values: [Double]) -> CGRect? {
        guard values.count == 4 else { return nil }
        return CGRect(x: values[0], y: values[1], width: values[2], height: values[3])
    }

    /// Where the first place of `words` in the node's text is, when AX can say. Letter case is ignored.
    static func wordsRect(of node: AXNode, words: String) -> CGRect? {
        guard let text = node.value, let found = text.range(of: words, options: .caseInsensitive) else { return nil }
        let utf16 = NSRange(found, in: text)
        var range = CFRange(location: utf16.location, length: utf16.length)
        guard let parameter = AXValueCreate(.cfRange, &range) else { return nil }
        var value: CFTypeRef?
        let attribute = kAXBoundsForRangeParameterizedAttribute as CFString
        guard AXUIElementCopyParameterizedAttributeValue(node.element, attribute, parameter, &value) == .success,
              let value, CFGetTypeID(value) == AXValueGetTypeID() else { return nil }
        var rect = CGRect.zero
        guard AXValueGetValue(value as! AXValue, .cgRect, &rect), rect.width > 0 else { return nil }
        return rect
    }
}

/// One spot on a thing: where the part that is meant is now, and whether a window lies over its middle.
struct MarkThingLook {
    let node: AXNode
    let share: CGRect
    let sight: MarkSight

    func place() -> MarkPlace {
        guard let snapshot = ElementReader.snapshot(node), let frame = MarkSight.frame(snapshot.frame) else { return .gone }
        let rect = MarkSight.rect(share, in: frame)
        let middle = CGPoint(x: rect.midX, y: rect.midY)
        return sight.tracked(rect, covered: sight.covered(middle, owner: snapshot.pid), fields: sight.fields(of: snapshot.pid))
    }
}
