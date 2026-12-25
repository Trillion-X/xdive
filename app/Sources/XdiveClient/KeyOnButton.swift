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

    /// A page doesn't say which button its form sends itself off with. So: those of the nearest part around the field that has any.
    private static func formButtons(around field: AXNode) -> [AXNode] {
        var part = field.parent
        for _ in 0..<8 {
            guard let here = part, !["AXWebArea", "AXWindow", "AXApplication"].contains(here.role) else { return [] }
            var found: [AXNode] = [], stack = [here], seen = 0
            while let node = stack.popLast(), seen < 120, found.count < 8 {
                seen += 1
                if node.role == "AXButton" { if node.enabled { found.append(node) } } else if !node.isText { stack += node.children.reversed() }
            }
            if !found.isEmpty { return found }
            part = here.parent
        }
        return []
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
