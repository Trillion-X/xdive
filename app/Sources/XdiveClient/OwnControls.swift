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

/// Something of xdive's own that somebody can be shown: a tour points at it, and so does an AI that talks a person through. `tour-words.json`
/// names them all, the same file the service checks a tour against.
public struct OwnThing: Decodable, Equatable, Sendable {
    public var `in`: String, query, `is`, says, cursor_may, behind: String?
    public var isField: Bool { `is` == "field" }
    var key: String { "\(`in`) \(query ?? "")" }

    /// What xdive is called where AIs read the names of programs.
    static let app = "xDive"
    public static let all: [OwnThing] = {
        struct File: Decodable { var things: [OwnThing] }
        return Bundle.xdiveClient.file("tour-words.json", in: "Tokens").flatMap { try? Data(contentsOf: $0) }.flatMap { try? JSONDecoder().decode(File.self, from: $0) }?.things ?? []
    }()

    /// Where it is now, whichever thread asks. Only xdive itself knows that, and only main can ask it.
    public func place() -> MarkPlace {
        AsksItself.onMain(within: AsksItself.longest, otherwise: .hidden) { MainActor.assumeIsolated { OwnControls.place(of: self) } }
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
    /// Nothing lies over this point of the window, so it is seen there. What lets every click through hides nothing.
    static var isInSight: (NSWindow, CGPoint) -> Bool = { $0.windowNumber == NSWindow.windowNumber(at: $1, belowWindowWithWindowNumber: 0) }
    /// Where xdive's icon is in the menu bar, as AppKit counts. The app says it.
    public static var icon: () -> CGRect? = { nil }
    private var isReading = false
    private static var readers = 0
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

    /// A page of Settings builds its rows only once they come near. Goes on by most of what one sees of it, or back to its top. False: it
    /// was there already.
    @discardableResult public static func scrolls(_ screen: String, toTop: Bool = false) -> Bool {
        guard let mark = mark(screen), let sight = place(mark) else { return false }
        func pages(in view: NSView?) -> [NSScrollView] {
            guard let view, !view.isHidden else { return [] }
            return [view as? NSScrollView].compactMap { $0 } + view.subviews.flatMap { pages(in: $0) }
        }
        func much(_ view: NSView) -> CGFloat { view.bounds.width * view.bounds.height }
        let there = pages(in: mark.window?.contentView).filter { place($0).map { sight.contains(CGPoint(x: $0.midX, y: $0.midY)) } == true }
        guard let page = there.max(by: { much($0) < much($1) }), let whole = page.documentView else { return false }
        let clip = page.contentView
        var next = clip.bounds
        next.origin.y = toTop ? whole.frame.minY - next.height : next.minY + next.height * 0.7
        next = clip.constrainBoundsRect(next)
        guard abs(next.minY - clip.bounds.minY) > 1 else { return false }
        clip.scroll(to: next.origin)
        page.reflectScrolledClipView(clip)
        return true
    }

    // MARK: Controls

    /// SwiftUI says what is in its views only while something like a screen reader asks. Goes back to what it was, because somebody may
    /// be listening to their Mac.
    public func read(_ isOn: Bool) {
        guard isOn != isReading else { return }
        isReading = isOn
        Self.readers += isOn ? 1 : -1
        guard !NSWorkspace.shared.isVoiceOverEnabled else { return }
        NSApplication.shared.accessibilitySetValue(Self.readers > 0, forAttribute: Self.reading)
    }

    /// The control on this screen that is called so, or whose name says more after that ("Notifications, 3 unread", "Message Ada…").
    /// `isField`: only one to write in.
    public func find(_ name: String, isField: Bool = false, on screen: String) -> Control? { Self.find([(name, isField)], on: screen)[0] }

    /// The same for several, in one look.
    private static func find(_ wanted: [(name: String, isField: Bool)], on screen: String) -> [Control?] {
        // The best one for each: it is called so, its name goes on, or it is only words that stand there.
        var found = [[Control?]](repeating: [nil, nil, nil], count: wanted.count)
        guard !wanted.isEmpty, let mark = mark(screen), let window = mark.window, let whole = place(mark) else { return found.map { $0[0] } }
        func goesOn(_ name: String, after start: String) -> Bool {
            name.hasPrefix(start) && (start.hasSuffix(" ") || name.dropFirst(start.count).first.map(":,.".contains) == true)
        }
        /// True: everything is found.
        func look(_ element: Any?, _ depth: Int) -> Bool {
            guard let element = element as? NSObject, depth < 60 else { return false }
            // A list of AppKit's tells its rows only in the old way, so they come from what it shows.
            if let list = element as? NSTableView {
                return (0..<list.numberOfRows).contains { list.rowView(atRow: $0, makeIfNecessary: false)?.subviews.contains { look($0, depth + 1) } == true }
            }
            func ask(_ question: String) -> Any? {
                let question = NSSelectorFromString(question)
                return element.responds(to: question) ? element.perform(question)?.takeUnretainedValue() : nil
            }
            let names = ["accessibilityLabel", "accessibilityTitle", "accessibilityPlaceholderValue"].compactMap { ask($0) as? String }
            let role = ask("accessibilityRole") as? String, words = role == NSAccessibility.Role.staticText.rawValue ? ask("accessibilityValue") as? String : nil
            for (n, one) in wanted.enumerated() where found[n][0] == nil {
                let fits = names.contains(one.name) ? 0 : names.contains { goesOn($0, after: one.name) } ? 1 : words == one.name ? 2 : nil
                guard let fits, found[n][fits] == nil, !one.isField || isField(role) else { continue }
                let control = Control(element: element, window: window)
                guard let frame = control.frame, whole.contains(CGPoint(x: frame.midX, y: frame.midY)) else { continue }
                found[n][fits] = control
            }
            return !found.contains { $0[0] == nil } || (ask("accessibilityChildren") as? [Any] ?? []).contains { look($0, depth + 1) }
        }
        _ = look(window.contentView, 0)
        return found.map { $0.compactMap { $0 }.first }
    }

    // MARK: For an AI that shows a person around

    /// The person's pointer is in one of xdive's windows, with nothing over it there.
    static var haveThePointer: Bool { marks.compactMap(\.window).contains { $0.frame.contains(NSEvent.mouseLocation) && isInSight($0, NSEvent.mouseLocation) } }

    /// What of `OwnThing.all` somebody sees now, and where. An AI hears of nothing else in xdive's own windows: a name there can hold what
    /// somebody wrote ("You: …").
    static func shown() -> [(thing: OwnThing, frame: CGRect)] {
        var shown = OwnThing.all.filter { $0.in == "menu-bar" }.compactMap { thing in icon().map { (thing, shared($0)) } }
        for screen in open.sorted() {
            let things = OwnThing.all.filter { $0.in == screen && $0.query != nil }
            for (thing, control) in zip(things, find(things.map { ($0.query ?? "", $0.isField) }, on: screen)) {
                guard let control, case .at(let frame) = place(of: control) else { continue }
                lastShown[thing.key] = control
                shown.append((thing, frame))
            }
        }
        return shown
    }
    private static var lastShown: [String: Control] = [:]

    /// Where one of them is now.
    static func place(of thing: OwnThing) -> MarkPlace {
        if thing.in == "menu-bar" { return icon().map { .at(shared($0)) } ?? .gone }
        wakes()
        // It stays the same one when its words change, and asking only that one is quick.
        if let known = lastShown[thing.key], known.frame != nil { return place(of: known) }
        return shown().first { $0.thing == thing }.map { .at($0.frame) } ?? .gone
    }

    private static func place(of control: Control) -> MarkPlace {
        guard let window = control.window, let frame = control.frame else { return .gone }
        return isInSight(window, shared(CGRect(x: frame.midX, y: frame.midY, width: 0, height: 0)).origin) ? .at(frame) : .hidden
    }

    /// For as long as somebody asks, SwiftUI says what is in xdive's windows. True: it only begins to, and needs a moment.
    @discardableResult static func wakes() -> Bool {
        guard !open.isEmpty else { return false }
        let wasAsleep = !forAIs.isReading
        forAIs.read(true)
        sleeps?.invalidate()
        sleeps = Timer.scheduledTimer(withTimeInterval: 10, repeats: false) { _ in
            MainActor.assumeIsolated {
                forAIs.read(false)
                lastShown = [:]
            }
        }
        return wasAsleep
    }
    private static let forAIs = OwnControls()
    private static var sleeps: Timer?
    /// How long SwiftUI needs until it says what is there.
    static let wakesWithin = 0.15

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
