import AppKit
import ApplicationServices
import CoreGraphics
import XdiveCore

extension AXNode: ContextNode {}

/// A thing on a screen as the walk reads it: AXNode in the app, a made-up tree in tests.
protocol ScreenNode: ContextNode {
    /// Everything the walk needs about it, asked for in one go. Nil when it is gone.
    func facts() -> NodeFacts<Self>?
    /// What it says or holds, up to `characters`. Asked for only when the walk may list it, never for a password field.
    func says(atMost characters: Int) -> String
    func isSameElement(as other: Self) -> Bool
}

/// What the walk reads of a thing.
struct NodeFacts<Child> {
    var role = "", subrole = "", title = "", label = "", placeholder = "", help = "", identifier = ""
    var frame: CGRect?
    var enabled = true
    var pid: pid_t = 0
    var children: [Child] = []
}

extension ElementSnapshot {
    /// What the list keeps of a thing, from its facts. The walk and the check right before a press both build it this way.
    init?<C>(facts f: NodeFacts<C>) {
        guard !f.role.isEmpty, let frame = f.frame else { return nil }
        self.init(role: f.role, name: [f.title, f.label, f.placeholder, f.identifier].joined(separator: "\u{1F}"),
                  frame: [Double(frame.minX), Double(frame.minY), Double(frame.width), Double(frame.height)], enabled: f.enabled, pid: f.pid)
    }
}

/// Where the walk starts: a window, an open menu or popover, the menu bar, the Dock. `own` is its window's index in the screen's
/// windows, and `dialog` the text of the dialog it opens in.
struct ScreenRoot<N: ScreenNode> {
    var node: N
    var own: Int
    var dialog = ""
}

/// What the walk reads things against: the display, and on the whole screen its windows front to back. `covering` is true only
/// for the whole screen, which leaves out what is covered and what is hidden; one program is read as it stands.
struct ScreenView {
    var mapping: Mapping
    var windows: [ScreenWindow] = []
    var covering = false

    var display: CGRect {
        CGRect(x: mapping.display.x, y: mapping.display.y, width: mapping.display.widthPt, height: mapping.display.heightPt)
    }

    /// Whether anybody sees something of this window. One that says nothing can still be in front of them.
    func shows(_ own: Int) -> Bool {
        !covering || windows.indices.contains(own) && windows[own].shared && ScreenParts.isSeen(windows[own].frame, own: own, windows: windows, display: display)
    }

    /// The index of the window an AX window is: same program, same place (within a point).
    func index(of window: AXNode) -> Int? {
        guard let frame = window.frame else { return nil }
        let pid = window.pid
        return windows.firstIndex { w in
            w.pid == pid && abs(w.frame.minX - frame.minX) <= 1 && abs(w.frame.minY - frame.minY) <= 1
                && abs(w.frame.width - frame.width) <= 1 && abs(w.frame.height - frame.height) <= 1
        }
    }

    /// The window an open menu or popover of this program sits on: the one its middle is in, else 0.
    func index(containing node: AXNode) -> Int {
        guard let frame = node.frame else { return 0 }
        let pid = node.pid, middle = CGPoint(x: frame.midX, y: frame.midY)
        return windows.firstIndex { $0.pid == pid && $0.frame.contains(middle) } ?? 0
    }
}

/// The walk over one part of the screen, the same for the whole screen and for one program.
enum ScreenWalk {
    /// A thing the walk listed: its handle, what goes on the wire, and its snapshot for the check before a press.
    typealias Listed<N> = (node: N, info: AXElementInfo, snapshot: ElementSnapshot)
    /// `hasPage`: it came past a web page that says what is in it.
    typealias Found<N> = (elements: [Listed<N>], truncated: Bool, hasPage: Bool)

    /// Named containers, listed with their name and their role as it is.
    static let areaRoles: Set<String> = [
        "AXWindow", "AXWebArea", "AXToolbar", "AXTabGroup", "AXSheet", "AXDialog", "AXPopover", "AXMenu", "AXTable", "AXOutline", "AXList", "AXGroup",
    ]

    /// Walks the roots in the order given, depth first, and lists what the rules allow: at most `limit` elements, `maxNodes` things
    /// looked at, and nothing after `deadline`. `truncated` says whether anything was left unread.
    static func read<N: ScreenNode>(_ roots: [ScreenRoot<N>], app: String?, view: ScreenView, limit: Int, maxNodes: Int = 4000,
                                    deadline: Date) -> Found<N> {
        let display = view.display
        var stack = roots.enumerated().reversed().map { ScreenVisit(node: $0.element.node, dialog: $0.element.dialog, clip: display, own: $0.element.own, isRoot: true, group: $0.offset) }
        var out: [Listed<N>] = []
        var (seen, hasPage) = (0, false)
        while !stack.isEmpty {
            if out.count >= limit || seen >= maxNodes || Date() >= deadline { return (out, true, hasPage) }
            let visit = stack.removeLast()
            seen += 1
            // A container that is a root is walked once, from its own entry, not again inside the window it sits in.
            if !visit.isRoot, roots.contains(where: { $0.node.isSameElement(as: visit.node) }) { continue }
            // A window its owner hides from pictures shows nothing, not even to the walk.
            if visit.isRoot, view.covering, view.windows.indices.contains(visit.own), !view.windows[visit.own].shared { continue }
            guard let facts = visit.node.facts(), !ElementContext.isSecure(role: facts.role, subrole: facts.subrole) else { continue }  // gone, or a password field and all under it
            hasPage = hasPage || facts.role == "AXWebArea" && !facts.children.isEmpty
            var visible: CGRect?
            if let frame = facts.frame, frame.width > 1, frame.height > 1 {
                let part = frame.intersection(visit.clip)
                // Scrolled or cut away: the part that is seen is nothing, so nothing under it is asked for.
                guard part.width > 0, part.height > 0 else { continue }
                visible = part
            }
            let role = facts.role, subrole = facts.subrole
            let windowGroup = visit.isRoot && ["AXWindow", "AXSheet", "AXDialog", "AXPopover"].contains(role)
                ? "\(facts.pid):\(visit.group)" : visit.windowGroup
            let name = facts.title.isEmpty ? facts.label : facts.title
            let layer = ElementContext.layer(role: role, subrole: subrole) ?? visit.layer
            if let part = visible, roles.contains(role) || (areaRoles.contains(role) && !name.isEmpty),
               !view.covering || ScreenParts.isSeen(part, own: visit.own, windows: view.windows, display: display) {
                let placeholder = facts.placeholder, id = facts.identifier
                let help = String(facts.help.prefix(ElementContext.nameLimit))
                let value = visit.node.says(atMost: role == "AXTextArea" ? textAreaLimit : valueLimit)
                let named = !(facts.title.isEmpty && facts.label.isEmpty && id.isEmpty && placeholder.isEmpty && value.isEmpty)
                if named || ElementContext.listsUnnamed(pressable: AXNode.pressRoles.contains(role), help: help, ancestor: visit.ancestor),
                   let p0 = view.mapping.toShot(part.minX, part.minY),
                   let p1 = view.mapping.toShot(min(part.maxX, display.maxX - 0.5), min(part.maxY, display.maxY - 0.5)),
                   let snapshot = ElementSnapshot(facts: facts) {
                    let unnamed = facts.title.isEmpty && facts.label.isEmpty && placeholder.isEmpty && help.isEmpty && id.isEmpty
                    var info = AXElementInfo(
                        role: AXSearch.reportedRole(role: role, subrole: subrole), title: facts.title.nilIfEmpty, label: facts.label.nilIfEmpty,
                        placeholder: placeholder.nilIfEmpty, id: id.nilIfEmpty, value: value.nilIfEmpty,
                        x: p0.x, y: p0.y, w: max(1, p1.x - p0.x), h: max(1, p1.y - p0.y),
                        help: help.nilIfEmpty, ancestor: unnamed ? visit.ancestor.nilIfEmpty : nil,
                        dialog: visit.dialog.nilIfEmpty, layer: layer, app: app, inside: visit.inside.nilIfEmpty)
                    info.windowGroup = windowGroup
                    out.append((visit.node, info, snapshot))
                }
            }
            // Text fields and buttons rarely hold more actionable children.
            if !AXNode.textRoles.contains(role) {
                let childClip = role == "AXWindow" || role == "AXScrollArea" ? (visible ?? visit.clip) : visit.clip
                let childDialog = ElementContext.isDialog(role: role, subrole: subrole, title: name)
                    ? ElementContext.dialogText(of: visit.node, title: name) : visit.dialog
                stack += facts.children.reversed().map { child in
                    ScreenVisit(node: child, ancestor: ElementContext.ancestor(role: role, ownName: name, inherited: visit.ancestor),
                                dialog: childDialog, inside: name.isEmpty ? visit.inside : String(name.prefix(ElementContext.nameLimit)),
                                layer: layer, clip: childClip, own: visit.own, isRoot: false, group: visit.group, windowGroup: windowGroup)
                }
            }
        }
        return (out, false, hasPage)
    }

    static let roles: Set<String> = AXNode.textRoles.union(AXNode.pressRoles).union([
        "AXStaticText", "AXCell", "AXRow", "AXImage", "AXLink", "AXDisclosureTriangle", "AXDockItem",
    ])
    static let valueLimit = 120
    static let textAreaLimit = 4000
}

/// A thing the walk has yet to read, with what it inherits from above it.
struct ScreenVisit<N: ScreenNode> {
    var node: N
    var ancestor = ""
    var dialog = ""
    var inside = ""
    var layer: String?
    var clip: CGRect
    var own: Int
    var isRoot: Bool
    var group: Int
    var windowGroup: String?
}

/// Answers `ax.query`: the actionable elements of the target app (or, only
/// in a session without a target, the frontmost app) with their frames in
/// screenshot pixels. The brain matches spoken targets ("the search field",
/// "the second result") against these before it pays for a grounding model.
public enum AXSearch {
    static let roles = ScreenWalk.roles

    /// The app AX may read. With a target set, only that target: the process
    /// instance the capture is bound to (pid plus start time) when there is
    /// one, else the target by name, bundle id or pid; nil when it is not
    /// running. Never another app then, not even the frontmost one. Only a
    /// session without a target falls back to the frontmost app.
    public static func app(target: String?, bound: ProcessIdentity? = nil) -> NSRunningApplication? {
        if let t = target {
            if let b = bound {
                guard ProcessIdentity.stillBound(b, current: ProcessIdentity.of(b.pid)) else { return nil }
                return NSRunningApplication(processIdentifier: b.pid)
            }
            return ScreenCapturer.targetProcess(t)
        }
        let own = ProcessInfo.processInfo.processIdentifier
        if let f = Apps.frontmost, f.processIdentifier != own { return f }
        return nil
    }

    /// Password fields (NSSecureTextField reports role AXTextField with
    /// subrole AXSecureTextField) are never listed, so their values never leave.
    public static func isSecure(role: String, subrole: String) -> Bool {
        ElementContext.isSecure(role: role, subrole: subrole)
    }

    /// The role the brain sees. A search field is a text field with subrole
    /// AXSearchField and is reported as AXSearchField: the safety gate lets
    /// Return there search without asking, and never trusts a field's label
    /// for that ("Email address" is a form field).
    public static func reportedRole(role: String, subrole: String) -> String {
        role == "AXTextField" && subrole == "AXSearchField" ? "AXSearchField" : role
    }

    /// The walk behind `ElementReader.table` and the program answers: one program's things, with their handles and snapshots.
    /// Nothing is left out for being covered, because the program may be behind others on purpose.
    static func collect(of a: NSRunningApplication?, mapping: Mapping?, limit: Int, maxNodes: Int, until end: Date = .distantFuture) -> ScreenPart {
        guard let a, let m = mapping, a.processIdentifier != ProcessInfo.processInfo.processIdentifier else { return ([], false, false) }
        let view = ScreenView(mapping: m)
        let root = AXNode.application(pid: a.processIdentifier)
        return read(placesByName(of: root, view: view), of: a.processIdentifier, app: a.localizedName, view: view,
                    limit: limit, maxNodes: maxNodes, until: end)
    }

    /// Something in a window of xdive's own, as an AI may see it: what the list calls it, and never what it is called on the screen.
    static func own(_ thing: OwnThing, at frame: CGRect, mapping: Mapping) -> ElementEntry<AXNode>? {
        guard let a = mapping.toShot(frame.minX, frame.minY), let b = mapping.toShot(frame.maxX, frame.maxY), let name = thing.query else { return nil }
        let role = thing.isField ? "AXTextField" : "AXButton", me = getpid()
        let info = AXElementInfo(role: role, title: name.trimmingCharacters(in: .whitespaces), x: a.x, y: a.y, w: b.x - a.x, h: b.y - a.y, help: thing.says, app: OwnThing.app)
        let snapshot = ElementSnapshot(role: role, name: thing.key, frame: [frame.minX, frame.minY, frame.width, frame.height], enabled: true, pid: me)
        return ElementEntry(info: info, actionable: true, snapshot: snapshot, ref: AXNode.application(pid: me))
    }

    /// Where the walk starts in a program that was asked for by name. The Dock has no window, so it is read as a whole. And many
    /// programs only live as a small symbol at the right of the menu bar.
    static func placesByName(of root: AXNode, view: ScreenView) -> [ScreenRoot<AXNode>] {
        var places = startingPlaces(of: root, view: view, bar: nil)
        if places.isEmpty { places = [ScreenRoot(node: root, own: 0)] }
        if let symbols = root.node("AXExtrasMenuBar") { places.append(ScreenRoot(node: symbols, own: 0)) }
        return places
    }

    /// Reads one program. One that is made like a web page and shows no page is asked for its names, unless nothing of it is seen
    /// here. `bar`: where the menu bar is among the places.
    private static func read(_ places: [ScreenRoot<AXNode>], of pid: pid_t, app: String?, view: ScreenView, bar: Int? = nil, limit: Int,
                             maxNodes: Int = 4000, until end: Date) -> ScreenPart {
        let found = ScreenWalk.read(places, app: app, view: view, limit: limit, maxNodes: maxNodes, deadline: end)
        let isHere = places.contains { $0.own != bar && view.shows($0.own) }
        return (found.elements, found.truncated, isHere && SecureFieldMask.askForNames(of: pid, showsPage: found.hasPage))
    }

    /// The switch of a program beside these words, in the points all screens share: macOS writes an app's name beside its switch.
    public static func toggle(beside words: String, of app: NSRunningApplication, on display: DisplayGeometry) -> CGRect? {
        let all = collect(of: app, mapping: Displays.mapping(for: display), limit: 600, maxNodes: 4000, until: Date().addingTimeInterval(1)).elements
        func place(_ one: ScreenWalk.Listed<AXNode>) -> CGRect { CGRect(x: one.snapshot.frame[0], y: one.snapshot.frame[1], width: one.snapshot.frame[2], height: one.snapshot.frame[3]) }
        let named = all.filter { one in [one.info.title, one.info.label, one.info.id, one.info.value].contains { $0?.localizedCaseInsensitiveContains(words) == true } }
        let isToggle = { (one: ScreenWalk.Listed<AXNode>) in ["AXCheckBox", "AXSwitch", "AXToggle"].contains(one.info.role) }
        return named.first(where: isToggle).map(place)
            ?? all.filter(isToggle).map(place).first { toggle in named.contains { abs(place($0).midY - toggle.midY) < 14 } }
    }

    /// What Return and Space would press in this program.
    static func keyboard(of app: NSRunningApplication, mapping: Mapping) -> AXKeyboard? {
        let root = AXNode.application(pid: app.processIdentifier), view = ScreenView(mapping: mapping)
        guard let on = root.focused else { return nil }
        // A sheet has a button of its own, and counts before the window it hangs on.
        let window = on.node(kAXTopLevelUIElementAttribute) ?? on.node(kAXWindowAttribute) ?? root.node(kAXFocusedWindowAttribute)
        func info(_ node: AXNode?) -> AXElementInfo? {
            guard let node else { return nil }
            let place = ScreenRoot(node: node, own: 0, dialog: ElementContext.inheritedDialogText(node))
            return ScreenWalk.read([place], app: app.localizedName, view: view, limit: 1, maxNodes: 1, deadline: Date().addingTimeInterval(0.2)).elements.first?.info
        }
        let keyboard = AXKeyboard(on: info(on), return: info(window?.node(kAXDefaultButtonAttribute)), window: on.node(kAXWindowAttribute)?.title)
        return keyboard.on == nil && keyboard.return == nil ? nil : keyboard
    }

    /// Where a program's walk starts: open menus, popovers, sheets and dialogs first, so the node and element caps never cut them for
    /// controls behind them. Then its windows, and with `bar` its menu bar.
    static func startingPlaces(of root: AXNode, view: ScreenView, bar: Int?) -> [ScreenRoot<AXNode>] {
        let windows = root.allWindows
        var out: [ScreenRoot<AXNode>] = []
        func add(_ node: AXNode, own: Int, dialog: String = "") {
            guard !out.contains(where: { $0.node.isSameElement(as: node) }) else { return }
            out.append(ScreenRoot(node: node, own: own, dialog: dialog))
        }
        for t in transientRoots(root, windows: windows) {
            add(t.node, own: view.index(containing: t.node), dialog: ElementContext.inheritedDialogText(t.node))
        }
        for w in windows {
            let own = view.index(of: w)
            if own == nil, view.covering { continue }  // not on this display now
            add(w, own: own ?? 0)
        }
        if let bar, let menuBar = root.node(kAXMenuBarAttribute) { add(menuBar, own: bar) }
        return out
    }

    /// The app's open menus, popovers, sheets and dialogs, found cheaply
    /// (a few attribute reads, no tree walk): dialog windows, sheets and
    /// popovers directly in a window, menus and popovers hanging off the
    /// app (context and pop-up menus), the open menu of the menu bar, and
    /// the container the focused element sits in. Closed menus have no
    /// frame and are left out. Never another app: everything comes from `root`.
    static func transientRoots(_ root: AXNode, windows: [AXNode]) -> [(node: AXNode, layer: String)] {
        var out: [(node: AXNode, layer: String)] = []
        func add(_ n: AXNode) {
            guard let layer = ElementContext.layer(role: n.role, subrole: n.subrole) else { return }
            guard let f = n.frame, f.width > 1, f.height > 1 else { return }
            if out.contains(where: { CFEqual($0.node.element, n.element) }) { return }
            out.append((n, layer))
        }
        root.children.forEach(add)  // context and pop-up menus
        for w in windows {
            add(w)  // a dialog or alert window
            w.children.forEach(add)  // its sheet or popover
        }
        // An open menu bar menu hangs off its selected item.
        if let bar = root.node(kAXMenuBarAttribute) {
            for item in bar.children where (item.attr(kAXSelectedAttribute) as? Bool) == true { item.children.forEach(add) }
        }
        // Focus sits in what just opened (a menu item, a popover's field).
        var p = root.focused
        for _ in 0..<16 {
            guard let n = p else { break }
            let role = n.role
            if ElementContext.layer(role: role, subrole: n.subrole) != nil {
                add(n)
                break
            }
            if role == "AXApplication" || role == "AXWindow" { break }
            p = n.parent
        }
        return out
    }

    /// A dialog's title and the text in it (static texts, a bounded walk,
    /// never under a password field), for the gate: "Delete “Report 12”?
    /// This cannot be undone."
    static func dialogText(_ d: AXNode, title: String, maxNodes: Int = 80) -> String {
        ElementContext.dialogText(of: d, title: title, maxNodes: maxNodes)
    }

    /// The focused element of the app AX may read (`app(target:bound:)`):
    /// its role, name (title, description, placeholder, help, else its
    /// nearest named ancestor) and the dialog around it. Never a value.
    /// Call it off the main thread: an app that hangs answers late.
    public static func focus(of a: NSRunningApplication?) -> (role: String, title: String, context: String)? {
        guard let a else { return nil }
        let root = AXNode.application(pid: a.processIdentifier)
        AXUIElementSetMessagingTimeout(root.element, 0.1)
        guard let f = root.focused else { return nil }
        let role = isSecure(role: f.role, subrole: f.subrole) ? "AXSecureTextField" : reportedRole(role: f.role, subrole: f.subrole)
        var title = ElementContext.name(title: f.title, label: f.label, placeholder: f.string("AXPlaceholderValue") ?? "",
                                        help: f.string(kAXHelpAttribute) ?? "")
        var context = ""
        var p = f.parent
        var depth = 0
        while let n = p, depth < 12, n.role != "AXApplication" {
            depth += 1
            let own = n.title.isEmpty ? n.label : n.title
            if title.isEmpty, n.role != "AXWindow", !own.isEmpty { title = String(own.prefix(ElementContext.nameLimit)) }
            if context.isEmpty, ElementContext.isDialog(role: n.role, subrole: n.subrole, title: own) {
                context = dialogText(n, title: own)
            }
            if !title.isEmpty && !context.isEmpty { break }
            p = n.parent
        }
        return (role, title, context)
    }

    /// The app's window rectangles in frame pixels (the same
    /// rectangles the capture mask keeps), so the brain can check that a
    /// frame shows nothing outside them.
    public static func windowRects(of a: NSRunningApplication?, mapping: Mapping?) -> [[Int]] {
        guard let a, let m = mapping else { return [] }
        return CaptureSource.maskRects(windows: ScreenCapturer.windowBounds(pid: a.processIdentifier), mapping: m)
    }
}

extension AXNode: ScreenNode {
    /// The attributes the walk needs, in one AX call. An attribute that is missing comes back as an error value and reads as absent.
    func facts() -> NodeFacts<AXNode>? {
        AXUIElementSetMessagingTimeout(element, 0.1)
        let names = [kAXRoleAttribute, kAXSubroleAttribute, kAXTitleAttribute, kAXDescriptionAttribute, "AXPlaceholderValue", kAXHelpAttribute,
                     kAXIdentifierAttribute, kAXPositionAttribute, kAXSizeAttribute, kAXEnabledAttribute, kAXChildrenAttribute]
        let values: CFArray? = AsksItself.ask(element, otherwise: nil) {
            var values: CFArray?
            return AXUIElementCopyMultipleAttributeValues(element, names as CFArray, AXCopyMultipleAttributeOptions(rawValue: 0), &values) == .success ? values : nil
        }
        guard let list = values as? [AnyObject], list.count == names.count
        else { return nil }
        let got: [AnyObject?] = list.map { item in
            CFGetTypeID(item) == AXValueGetTypeID() && AXValueGetType(item as! AXValue) == .axError ? nil : item
        }
        var frame: CGRect?
        if let p = got[7], let s = got[8], CFGetTypeID(p) == AXValueGetTypeID(), CFGetTypeID(s) == AXValueGetTypeID() {
            var point = CGPoint.zero
            var size = CGSize.zero
            AXValueGetValue(p as! AXValue, .cgPoint, &point)
            AXValueGetValue(s as! AXValue, .cgSize, &size)
            frame = CGRect(origin: point, size: size)
        }
        return NodeFacts(role: got[0] as? String ?? "", subrole: got[1] as? String ?? "", title: got[2] as? String ?? "",
                         label: got[3] as? String ?? "", placeholder: got[4] as? String ?? "", help: got[5] as? String ?? "",
                         identifier: got[6] as? String ?? "", frame: frame, enabled: got[9] as? Bool ?? true, pid: pid,
                         children: (got[10] as? [AXUIElement] ?? []).map(AXNode.init))
    }

    func says(atMost characters: Int) -> String {
        AXUIElementSetMessagingTimeout(element, 0.1)
        return String((string(kAXValueAttribute) ?? "").prefix(characters))
    }

    func isSameElement(as other: AXNode) -> Bool { CFEqual(element, other.element) }
}

extension AXSearch {
    /// The processes' windows on this display, front to back: owner, layer, frame, alpha and sharing only, never a name.
    static func screenWindows(display: CGRect) -> [ScreenWindow] {
        let rows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        return rows.compactMap { row in
            guard let pid = row[kCGWindowOwnerPID as String] as? Int32, let layer = row[kCGWindowLayer as String] as? Int,
                  let bounds = row[kCGWindowBounds as String] as? [String: Any], let frame = CGRect(dictionaryRepresentation: bounds as CFDictionary),
                  frame.intersects(display)
            else { return nil }
            return ScreenWindow(pid: pid, layer: layer, frame: frame, alpha: row[kCGWindowAlpha as String] as? Double ?? 1,
                                shared: (row[kCGWindowSharingState as String] as? Int ?? 1) != 0)
        }
    }

    /// Whether what is seen at this place belongs to this program.
    static func isOnTop(_ pid: pid_t, at point: CGPoint, mapping: Mapping) -> Bool {
        let display = ScreenView(mapping: mapping).display
        return HandSight.program(at: point, of: screenWindows(display: display), on: display) == pid
    }

    /// `coming`: a program was just asked for its names, and doesn't say them yet. A moment later there is more.
    typealias ScreenPart = (elements: [ScreenWalk.Listed<AXNode>], truncated: Bool, coming: Bool)

    /// The most things one answer lists.
    static let listed = 1500
    /// Programs found with no small symbols at the right of the menu bar.
    static let withoutExtras = ProgramsWithoutExtras()
    /// So many programs are read side by side. More would only wait for each other.
    private static let sideBySide = 16

    /// The whole screen as a person sees it: each program with a window on this display (the one in front first, 600 things, the
    /// others 200 each), the menu bar of the program in front, the Dock, and the small symbols at the right of the menu bar of every
    /// running program. What is covered or scrolled away is left out. All of it takes at most 1 s. `windows` are the places
    /// of the windows, without xDive's own and without see-through overlays. Nothing is read in an app that `isClosed` to AIs.
    static func screen(mapping: Mapping, isClosed: (pid_t) -> Bool = { _ in false }) -> (part: ScreenPart, windows: Places) {
        let end = Date().addingTimeInterval(1.0)
        let display = ScreenView(mapping: mapping).display
        let windows = screenWindows(display: display)
        let view = ScreenView(mapping: mapping, windows: windows, covering: true)
        let me = ProcessInfo.processInfo.processIdentifier
        let front = Apps.frontmost?.processIdentifier
        let pids = programs(front: front, windows: windows, display: display, isClosed: isClosed)
        let menuBar = windows.firstIndex { $0.layer == Int(CGWindowLevelForKey(.mainMenuWindow)) } ?? 0
        var reads: [(Date) -> ScreenPart] = pids.map { pid in
            let isFront = pid == front
            return { end in readProgram(pid, front: isFront, bar: menuBar, view: view, until: end) }
        }
        // By its window: macOS doesn't always name the Dock among the running apps.
        if let window = windows.firstIndex(where: { $0.layer == Int(CGWindowLevelForKey(.dockWindow)) && Apps.isDock($0.pid) }) {
            reads.append { end in readDock(windows[window].pid, own: window, view: view, until: end) }
        }
        for app in NSWorkspace.shared.runningApplications where app.activationPolicy != .prohibited && app.processIdentifier != me
            && !withoutExtras.has(app.processIdentifier) && !isClosed(app.processIdentifier) {
            let pid = app.processIdentifier
            reads.append { end in readExtras(pid, own: menuBar, view: view, until: end) }
        }
        let shown = windows.filter { $0.pid != me && !ScreenParts.isOverlay($0, display: display) }
        let places = places(of: shown, mapping: mapping, isClosed: isClosed)
        return (gather(reads, until: end), places)
    }

    /// Rectangles in picture pixels, front first, and which of them, counted from 0, belong to an app that is closed to AIs.
    typealias Places = (rects: [[Int]], closed: [Int])
    static func places(of windows: [ScreenWindow], mapping: Mapping, isClosed: (pid_t) -> Bool) -> Places {
        var all: Places = ([], [])
        for w in windows {
            guard let rect = CaptureSource.maskRects(windows: [(Double(w.frame.minX), Double(w.frame.minY), Double(w.frame.width), Double(w.frame.height))], mapping: mapping).first else { continue }
            if isClosed(w.pid) { all.closed.append(all.rects.count) }
            all.rects.append(rect)
        }
        return all
    }

    /// The programs with something to read in sight, the one in front first.
    static func programs(front: pid_t?, windows: [ScreenWindow], display: CGRect, isClosed: (pid_t) -> Bool,
                         me: pid_t = ProcessInfo.processInfo.processIdentifier, isOne: (pid_t) -> Bool = { NSRunningApplication(processIdentifier: $0) != nil }) -> [pid_t] {
        var pids: [pid_t] = []
        if let front, front != me { pids.append(front) }
        for w in windows where w.pid != me && w.alpha > 0 && !ScreenParts.isOverlay(w, display: display) && !pids.contains(w.pid) && isOne(w.pid) {
            pids.append(w.pid)
        }
        return pids.filter { !isClosed($0) }
    }

    private static func readProgram(_ pid: pid_t, front: Bool, bar: Int, view: ScreenView, until end: Date) -> ScreenPart {
        let root = AXNode.application(pid: pid)
        AXUIElementSetMessagingTimeout(root.element, 0.1)
        let bar = front ? bar : nil
        return read(startingPlaces(of: root, view: view, bar: bar), of: pid, app: NSRunningApplication(processIdentifier: pid)?.localizedName,
                    view: view, bar: bar, limit: front ? 600 : 200, until: min(end, Date().addingTimeInterval(front ? 1.0 : 0.5)))
    }

    private static func readDock(_ pid: pid_t, own: Int, view: ScreenView, until end: Date) -> ScreenPart {
        let dock = AXNode.application(pid: pid)
        AXUIElementSetMessagingTimeout(dock.element, 0.1)
        let found = ScreenWalk.read([ScreenRoot(node: dock, own: own)], app: "Dock", view: view, limit: 200,
                                    deadline: min(end, Date().addingTimeInterval(0.5)))
        return (found.elements, found.truncated, false)
    }

    /// The small symbols at the right of one program's menu bar, at most 0.05 s. A program with none is remembered for a minute.
    private static func readExtras(_ pid: pid_t, own: Int, view: ScreenView, until end: Date) -> ScreenPart {
        let root = AXNode.application(pid: pid)
        AXUIElementSetMessagingTimeout(root.element, 0.05)
        guard let extras = root.node("AXExtrasMenuBar") else {
            withoutExtras.add(pid)
            return ([], false, false)
        }
        let found = ScreenWalk.read([ScreenRoot(node: extras, own: own)], app: NSRunningApplication(processIdentifier: pid)?.localizedName,
                                    view: view, limit: 200, deadline: min(end, Date().addingTimeInterval(0.05)))
        return (found.elements, found.truncated, false)
    }

    /// Runs the reads side by side and keeps what is back by `end`. The rest is cut and says so.
    private static func gather(_ reads: [(Date) -> ScreenPart], until end: Date) -> ScreenPart {
        let results = ScreenResults()
        let group = DispatchGroup()
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = sideBySide
        for (i, read) in reads.enumerated() {
            group.enter()
            queue.addOperation {
                defer { group.leave() }
                guard Date() < end else { return }
                results.put(i, read(end))
            }
        }
        _ = group.wait(timeout: .now() + max(0, end.timeIntervalSinceNow))
        let parts = results.close()
        let inOrder = reads.indices.compactMap { parts[$0] }
        return (inOrder.flatMap(\.elements), parts.count < reads.count || inOrder.contains(where: \.truncated), inOrder.contains(where: \.coming))
    }
}

/// Remembers for a minute, so the same programs are not asked again and again.
final class ProgramsWithoutExtras {
    private let lock = NSLock()
    private var until: [pid_t: Date] = [:]

    func add(_ pid: pid_t) {
        lock.lock()
        defer { lock.unlock() }
        until[pid] = Date().addingTimeInterval(60)
    }

    func has(_ pid: pid_t) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return (until[pid] ?? .distantPast) > Date()
    }
}

/// The reads that have finished, by their place in line. Once the time is up, a read that comes back late is dropped.
private final class ScreenResults {
    private let lock = NSLock()
    private var parts: [Int: AXSearch.ScreenPart] = [:]
    private var closed = false

    func put(_ i: Int, _ part: AXSearch.ScreenPart) {
        lock.lock()
        defer { lock.unlock() }
        if !closed { parts[i] = part }
    }

    func close() -> [Int: AXSearch.ScreenPart] {
        lock.lock()
        defer { lock.unlock() }
        closed = true
        return parts
    }
}
