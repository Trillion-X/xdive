import AppKit
import ScreenLookMacChrome
import SwiftUI

/// Says that a screen is drawn here, so that it can be found while it is open. There is nothing to see and nothing to click. A still
/// picture has none: it is no screen.
public struct ScreenMark: ViewModifier {
    private let address: String?, corner: Double?
    @Environment(\.livingAvatarStatic) private var isStill
    public init(_ address: String) { (self.address, corner) = (address, nil) }
    /// No screen, only something the eye takes for one thing, this round: a light on anything in it lights all of it.
    public init(corner: Double) { (address, self.corner) = (nil, corner) }
    public func body(content: Content) -> some View { if isStill { content } else { content.background(Here(address: address, corner: corner)) } }

    private struct Here: NSViewRepresentable {
        let address: String?, corner: Double?
        func makeNSView(context: Context) -> Mark { Mark() }
        func updateNSView(_ view: Mark, context: Context) { (view.address, view.corner) = (address, corner) }
    }

    final class Mark: NSView {
        static let all = NSHashTable<Mark>.weakObjects()
        var address: String?, corner: Double?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if window != nil { Self.all.add(self) } else { Self.all.remove(self) }
        }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        override func isAccessibilityElement() -> Bool { false }
    }
}

/// xdive's own controls, found by the names a screen reader would say. xdive asks its own windows, so macOS needs no permission for it,
/// and presses them from inside: the person's pointer stays where it is. Places are in the points all screens share.
@MainActor public final class OwnControls {
    /// One of them. It stays the same one when its words change ("Copy the line" turns into "Copied").
    public struct Control {
        fileprivate let element: NSObject
        fileprivate weak var window: NSWindow?

        @MainActor public var frame: CGRect? {
            guard let window, OwnControls.isOpen(window), let frame = element.value(forKey: "accessibilityFrame") as? NSRect, frame.width > 1, frame.height > 1 else { return nil }
            return OwnControls.shared(frame)
        }
        @MainActor public func press() { _ = element.perform(NSSelectorFromString("accessibilityPerformPress")) }
    }

    /// Tests and pictures have windows nobody sees.
    public static var isOpen: (NSWindow) -> Bool = { $0.isVisible }
    private var isReading = false
    private static let reading = NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface")

    public init() {}

    // MARK: Screens

    /// The addresses of the screens that are open now.
    public static var open: Set<String> { Set(marks.compactMap(\.address)) }

    /// Where the whole screen is.
    public static func frame(of screen: String) -> CGRect? { mark(screen).flatMap(place) }

    /// What something at this place is a part of, and how round that is (`ScreenMark(corner:)`): the smallest first, the window it is in
    /// last. None: it is a thing by itself.
    public static func around(_ frame: CGRect) -> [LitThing] {
        marks.compactMap { mark in
            guard let corner = mark.corner, let place = place(mark), place.contains(CGPoint(x: frame.midX, y: frame.midY)) else { return nil }
            return LitThing(place, corner: corner)
        }.sorted { $0.frame.width * $0.frame.height < $1.frame.width * $1.frame.height }
    }

    /// A whole screen as the eye takes it: the round thing that is most of it (`ScreenMark(corner:)`). Nil: its frame is all there is.
    public static func shape(of screen: String) -> LitThing? {
        guard let mark = mark(screen), let whole = place(mark) else { return nil }
        func much(_ one: CGRect) -> CGFloat { one.width * one.height }
        return marks.filter { $0.window === mark.window }.compactMap { one in one.corner.flatMap { corner in place(one).map { LitThing($0, corner: corner) } } }
            .filter { whole.insetBy(dx: -2, dy: -2).contains($0.frame) && much($0.frame) > much(whole) / 2 }.max { much($0.frame) < much($1.frame) }
    }

    private static var marks: [ScreenMark.Mark] { ScreenMark.Mark.all.allObjects.filter { $0.window.map(isOpen) == true && !$0.isHiddenOrHasHiddenAncestor && $0.bounds.width > 1 } }
    private static func mark(_ screen: String) -> ScreenMark.Mark? { marks.first { $0.address == screen } }
    private static func place(_ view: NSView) -> CGRect? { view.window.map { shared($0.convertToScreen(view.convert(view.bounds, to: nil))) } }

    /// From AppKit's corner to the one all screens share here.
    public static func shared(_ frame: CGRect) -> CGRect { CGRect(x: frame.minX, y: Displays.main.heightPt - frame.maxY, width: frame.width, height: frame.height) }

    // MARK: Controls

    /// SwiftUI says what is in its views only while something like a screen reader asks. Goes back to what it was, because somebody may
    /// be listening to their Mac.
    public func read(_ isOn: Bool) {
        guard isOn != isReading, !NSWorkspace.shared.isVoiceOverEnabled else { return }
        isReading = isOn
        NSApplication.shared.accessibilitySetValue(isOn, forAttribute: Self.reading)
    }

    /// The control on this screen that is called so, or whose name begins so. `isField`: only one to write in.
    public func find(_ name: String, isField: Bool = false, on screen: String) -> Control? {
        guard let mark = Self.mark(screen), let window = mark.window, let whole = Self.place(mark) else { return nil }
        var begins: Control?
        func look(_ element: Any?, _ depth: Int) -> Control? {
            guard let element = element as? NSObject, depth < 60 else { return nil }
            func ask(_ question: String) -> Any? {
                let question = NSSelectorFromString(question)
                return element.responds(to: question) ? element.perform(question)?.takeUnretainedValue() : nil
            }
            let names = ["accessibilityLabel", "accessibilityTitle", "accessibilityPlaceholderValue"].compactMap { ask($0) as? String }
            if names.contains(where: { $0.hasPrefix(name) }), !isField || Self.isField(ask("accessibilityRole") as? String) {
                let control = Control(element: element, window: window)
                if let frame = control.frame, whole.contains(CGPoint(x: frame.midX, y: frame.midY)) {
                    if names.contains(name) { return control }
                    begins = begins ?? control
                }
            }
            for child in ask("accessibilityChildren") as? [Any] ?? [] { if let found = look(child, depth + 1) { return found } }
            return nil
        }
        return look(window.contentView, 0) ?? begins
    }

    private static func isField(_ role: String?) -> Bool { [NSAccessibility.Role.textField, .textArea, .comboBox].contains { $0.rawValue == role } }

    /// Writes there, one letter after another, as somebody would. It goes by the clock: a busy Mac gets several at once, and it takes no
    /// longer there. Where something is written already, it stays as it is.
    public func write(_ text: String, into control: Control, each pause: Duration = .milliseconds(34)) async {
        guard let window = control.window, let at = control.frame, let field = Self.field(at: at, in: window.contentView) else { return }
        window.makeKey()
        window.makeFirstResponder(field)
        guard let editor = window.firstResponder as? NSTextView, editor.string.isEmpty else { return }
        let letters = Array(text), began = ContinuousClock.now
        var there = 0
        while there < letters.count {
            guard window.firstResponder === editor else { return }  // the person went somewhere else
            let due = min(max(Int((ContinuousClock.now - began) / pause), there) + 1, letters.count)
            editor.insertText(String(letters[there..<due]), replacementRange: NSRange(location: NSNotFound, length: 0))
            there = due
            try? await Task.sleep(for: pause)
        }
    }

    /// The view one writes in at this place.
    private static func field(at frame: CGRect, in view: NSView?) -> NSView? {
        guard let view else { return nil }
        if view is NSTextField || view is NSTextView, let own = place(view), own.intersects(frame) { return view }
        return view.subviews.lazy.compactMap { field(at: frame, in: $0) }.first
    }
}
