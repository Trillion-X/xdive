import ApplicationServices
import XdiveCore

/// The button a Return or Space would press. Nothing in it: nobody can tell what has the keys.
struct KeyOnButton {
    var buttons: [(node: AXNode, was: ElementSnapshot)] = []
    /// Role, names and dialog, as the service judges them. Never a value.
    var says: [String: String] = [:]
    /// Its title can change by itself, so it isn't compared here.
    var window: String?

    /// Whether the key would still press the same.
    func isStill(_ before: KeyOnButton) -> Bool {
        says == before.says && buttons.count == before.buttons.count
            && zip(buttons, before.buttons).allSatisfy { CFEqual($0.node.element, $1.node.element) && ElementCheck.changed($1.was, $0.was) == nil }
    }

    /// `typed`: inside a text. Its line break counts as a Return in a field of one line; in a larger text both are writing.
    static func now(in pid: pid_t, key: String, typed: Bool) -> KeyOnButton? {
        let app = AXNode.application(pid: pid)
        guard let keys = app.focused else { return typed ? nil : KeyOnButton() }
        let role = keys.role
        if !keys.isText, keys.isPressable, !["AXWebArea", "AXScrollArea", "AXApplication"].contains(role) {
            return KeyOnButton([keys], ["role": role])
        }
        // A larger text takes a line break. Everywhere else Return can stand for a button.
        guard key == "return", role != "AXTextArea" else { return nil }
        for around in ["AXTopLevelUIElement", kAXWindowAttribute] {
            if let button = keys.node(around)?.node(kAXDefaultButtonAttribute), button.enabled { return KeyOnButton([button], ["role": button.role, "in_a_field": String(keys.isText)]) }
        }
        let form = keys.isText ? formButtons(around: keys) : []
        return form.isEmpty ? nil : KeyOnButton(form, ["in_a_field": "true"])
    }

    /// Return in a field sends off its form, and any button of that form can be the one it stands for, however far away it is.
    /// Pages say where a form begins and ends, but not which of its buttons it is. One with too many buttons is a whole page, and
    /// some fields have no form: then those of the nearest part around the field that has any.
    static func formButtons<Part: PagePart>(around field: Part) -> [Part] {
        var nearest: [Part] = [], part = field.parent
        for step in 0..<40 {
            guard let here = part, !["AXWebArea", "AXWindow", "AXApplication"].contains(here.role) else { break }
            if here.subrole == "AXLandmarkForm" {
                let (found, isAll) = buttons(in: here, most: 24, parts: 600)
                if !found.isEmpty { return isAll || nearest.isEmpty ? found : nearest }
            }
            if nearest.isEmpty, step < 8 { nearest = buttons(in: here, most: 8, parts: 120).found }
            part = here.parent
        }
        return nearest
    }

    private static func buttons<Part: PagePart>(in part: Part, most: Int, parts: Int) -> (found: [Part], isAll: Bool) {
        var found: [Part] = [], stack = [part], seen = 0
        while seen < parts, found.count < most, let node = stack.popLast() {
            seen += 1
            if node.role == "AXButton" { if node.enabled { found.append(node) } } else if !node.isText { stack += node.children.reversed() }
        }
        return (found, stack.isEmpty)
    }

    init(_ buttons: [AXNode] = [], _ more: [String: String] = [:]) {
        self.buttons = buttons.compactMap { node in ElementReader.snapshot(node).map { (node, $0) } }
        guard let first = buttons.first else { return }
        says = more
        says["presses"] = buttons.map { ElementContext.name(title: $0.title, label: $0.label, placeholder: "", help: $0.string(kAXHelpAttribute) ?? "") }
            .joined(separator: "\u{1F}")
        says["dialog"] = ElementContext.inheritedDialogText(first)
        window = first.node(kAXWindowAttribute)?.title
    }
}

/// What a page says about one of its parts.
protocol PagePart {
    var role: String { get }
    var subrole: String { get }
    var enabled: Bool { get }
    var isText: Bool { get }
    var parent: Self? { get }
    var children: [Self] { get }
}

extension AXNode: PagePart {}
