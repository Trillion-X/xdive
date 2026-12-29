import AppKit
import ApplicationServices

/// Thin, fail-soft wrapper over the Accessibility API. Every call returns nil
/// or false instead of throwing, so the executor can fall back to events.
public struct AXNode: CustomStringConvertible {
    public let element: AXUIElement

    public init(_ element: AXUIElement) { self.element = element }

    public static func application(pid: pid_t) -> AXNode { AXNode(AXUIElementCreateApplication(pid)) }
    public static var systemWide: AXNode { AXNode(AXUIElementCreateSystemWide()) }

    public func attr(_ name: String) -> CFTypeRef? {
        AsksItself.ask(element, otherwise: nil) {
            var value: CFTypeRef?
            let err = AXUIElementCopyAttributeValue(element, name as CFString, &value)
            return err == .success ? value : nil
        }
    }

    public func string(_ name: String) -> String? {
        guard let v = attr(name) else { return nil }
        if let s = v as? String { return s }
        if let n = v as? NSNumber { return n.stringValue }
        return nil
    }

    public var role: String { string(kAXRoleAttribute) ?? "" }
    public var subrole: String { string(kAXSubroleAttribute) ?? "" }
    public var title: String { string(kAXTitleAttribute) ?? "" }
    public var identifier: String { string(kAXIdentifierAttribute) ?? "" }
    public var label: String { string(kAXDescriptionAttribute) ?? "" }
    public var value: String? { string(kAXValueAttribute) }
    public var enabled: Bool { (attr(kAXEnabledAttribute) as? Bool) ?? true }
    public var pid: pid_t {
        var p: pid_t = 0
        AXUIElementGetPid(element, &p)
        return p
    }

    public var children: [AXNode] {
        guard let arr = attr(kAXChildrenAttribute) as? [AXUIElement] else { return [] }
        return arr.map(AXNode.init)
    }

    public var parent: AXNode? {
        guard let v = attr(kAXParentAttribute), CFGetTypeID(v) == AXUIElementGetTypeID() else { return nil }
        return AXNode(v as! AXUIElement)
    }

    public var focused: AXNode? {
        guard let v = attr(kAXFocusedUIElementAttribute), CFGetTypeID(v) == AXUIElementGetTypeID() else { return nil }
        return AXNode(v as! AXUIElement)
    }

    public var windows: [AXNode] {
        guard let arr = attr(kAXWindowsAttribute) as? [AXUIElement] else { return [] }
        return arr.map(AXNode.init)
    }

    func node(_ name: String) -> AXNode? {
        guard let v = attr(name), CFGetTypeID(v) == AXUIElementGetTypeID() else { return nil }
        return AXNode(v as! AXUIElement)
    }

    /// Every window we can reach. `AXWindows` can come back empty (for example
    /// while the app's windows sit on another Space), so also try the main and
    /// focused window, the focused element's window, and window children.
    public var allWindows: [AXNode] {
        var out = windows
        let extra = [node(kAXMainWindowAttribute), node(kAXFocusedWindowAttribute), focused?.node(kAXWindowAttribute),
                     focused.flatMap { $0.role == "AXWindow" ? $0 : nil }]
        for case let w? in extra where !out.contains(where: { CFEqual($0.element, w.element) }) { out.append(w) }
        for c in children where c.role == "AXWindow" && !out.contains(where: { CFEqual($0.element, c.element) }) { out.append(c) }
        return out
    }

    /// Frame in Quartz global points (top-left origin).
    public var frame: CGRect? {
        guard let p = attr(kAXPositionAttribute), let s = attr(kAXSizeAttribute) else { return nil }
        var point = CGPoint.zero
        var size = CGSize.zero
        guard CFGetTypeID(p) == AXValueGetTypeID(), CFGetTypeID(s) == AXValueGetTypeID() else { return nil }
        AXValueGetValue(p as! AXValue, .cgPoint, &point)
        AXValueGetValue(s as! AXValue, .cgSize, &size)
        return CGRect(origin: point, size: size)
    }

    public var actions: [String] {
        AsksItself.ask(element, otherwise: []) {
            var names: CFArray?
            guard AXUIElementCopyActionNames(element, &names) == .success, let arr = names as? [String] else { return [] }
            return arr
        }
    }

    public func isSettable(_ name: String) -> Bool {
        AsksItself.ask(element, otherwise: false) {
            var settable = DarwinBoolean(false)
            return AXUIElementIsAttributeSettable(element, name as CFString, &settable) == .success && settable.boolValue
        }
    }

    @discardableResult
    public func perform(_ action: String) -> Bool { answer(to: action) == .success }

    /// What the app said to it. `.cannotComplete`: nothing in time, and it may have done it all the same.
    public func answer(to action: String) -> AXError {
        AsksItself.ask(element, otherwise: .cannotComplete) { AXUIElementPerformAction(element, action as CFString) }
    }

    @discardableResult
    public func set(_ name: String, _ value: CFTypeRef) -> Bool {
        AsksItself.ask(element, otherwise: false) { AXUIElementSetAttributeValue(element, name as CFString, value) == .success }
    }

    /// Hit test. On an application element the app itself answers, so this
    /// works even when other windows cover the point.
    public func element(at point: CGPoint) -> AXNode? {
        AsksItself.ask(element, otherwise: nil) {
            var out: AXUIElement?
            guard AXUIElementCopyElementAtPosition(element, Float(point.x), Float(point.y), &out) == .success else { return nil }
            return out.map(AXNode.init)
        }
    }

    /// Hit test with a fallback: when the app does not answer the hit test
    /// (seen right after launch), walk its windows for the smallest element
    /// whose frame holds the point.
    public func elementOrDeepest(at p: CGPoint) -> AXNode? {
        // Inactive apps can answer with an element that does not hold the point
        // (often their menu bar); ignore such hits.
        let hit = element(at: p).flatMap { h -> AXNode? in
            guard h.role != "AXApplication" else { return h }
            return (h.frame?.contains(p) ?? false) ? h : nil
        }
        // A hit on a leaf is final; a hit on a container (window, group) is
        // refined by walking down, because some apps answer coarse hit tests
        // when their window is not on the current Space.
        let containers: Set<String> = ["AXApplication", "AXWindow", "AXGroup", "AXScrollArea", "AXSplitGroup", "AXLayoutArea"]
        if let h = hit, !containers.contains(h.role) { return h }
        var best: (AXNode, CGFloat)?
        let roots = hit.map { $0.role == "AXApplication" ? allWindows : [$0] } ?? allWindows
        var stack = roots.filter { $0.frame?.contains(p) ?? false }
        var seen = 0
        while let n = stack.popLast(), seen < 3000 {
            seen += 1
            guard let f = n.frame, f.contains(p) else { continue }
            let area = f.width * f.height
            if best == nil || area <= best!.1 { best = (n, area) }
            stack.append(contentsOf: n.children)
        }
        return best?.0
    }

    /// Depth-first search, bounded so a huge tree cannot stall the executor.
    public func first(maxNodes: Int = 4000, where match: (AXNode) -> Bool) -> AXNode? {
        var stack = [self]
        var seen = 0
        while let n = stack.popLast(), seen < maxNodes {
            seen += 1
            if match(n) { return n }
            stack.append(contentsOf: n.children.reversed())
        }
        return nil
    }

    public static let textRoles: Set<String> = ["AXTextField", "AXTextArea", "AXSearchField", "AXComboBox"]
    public static let pressRoles: Set<String> = [
        "AXButton", "AXCheckBox", "AXRadioButton", "AXMenuItem", "AXMenuButton", "AXPopUpButton",
        "AXLink", "AXDisclosureTriangle", "AXMenuBarItem", "AXTab",
    ]

    public var isText: Bool { Self.textRoles.contains(role) }
    public var isPressable: Bool { Self.pressRoles.contains(role) || actions.contains(kAXPressAction) && role != "AXWindow" }

    /// A password field (NSSecureTextField reports role AXTextField with
    /// subrole AXSecureTextField). Its value is never read back or reported.
    public var isSecure: Bool { AXSearch.isSecure(role: role, subrole: subrole) }

    public var summary: [String: String] {
        var d = ["role": role]
        if !title.isEmpty { d["title"] = title }
        if !identifier.isEmpty { d["id"] = identifier }
        if !label.isEmpty { d["label"] = label }
        if !isSecure, let v = value, !v.isEmpty { d["value"] = String(v.prefix(200)) }
        return d
    }

    public var description: String {
        let name = [title, label, identifier].first(where: { !$0.isEmpty }) ?? ""
        return "\(role)\(name.isEmpty ? "" : " '\(name)'")\(value.map { " value='\($0.prefix(60))'" } ?? "")"
    }

    /// Sub-2ms bounded verification checking `expectedText` (case-insensitive substring match
    /// against titles, labels, and non-secure values) and optional `expectedRole` across the
    /// focused element, its parent, and breadth-first over target windows. With a `screen`, only over the windows on it.
    public func verifyExpectedText(
        _ expectedText: String,
        on screen: CGRect? = nil,
        expectedRole: String? = nil,
        maxNodes: Int = 600,
        budgetMs: Double = 2.0
    ) -> AXVerificationResult {
        let start = CFAbsoluteTimeGetCurrent()
        let needle = expectedText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !needle.isEmpty else {
            return AXVerificationResult(verified: true, matchedText: "", matchedRole: nil, elapsedMs: 0, nodesChecked: 0)
        }
        let deadline = start + max(0.0005, budgetMs / 1000.0)
        var checked = 0

        func checkNode(_ n: AXNode) -> AXVerificationResult? {
            checked += 1
            let r = n.role
            if let reqRole = expectedRole, !reqRole.isEmpty, !AXTextVerifier.roleMatches(actual: r, expected: reqRole) {
                return nil
            }
            let candidates: [String?] = [n.title, n.label, n.isSecure ? nil : n.value]
            if let matched = AXTextVerifier.matchSubstring(needle: needle, candidates: candidates) {
                let elapsed = (CFAbsoluteTimeGetCurrent() - start) * 1000.0
                return AXVerificationResult(
                    verified: true,
                    matchedText: matched,
                    matchedRole: r.isEmpty ? nil : r,
                    elapsedMs: elapsed,
                    nodesChecked: checked
                )
            }
            return nil
        }

        // Fast path 1: focused element & immediate parent (~0.2 ms)
        if let f = focused, AXTextVerifier.isOn(screen, { (f.role == "AXWindow" ? f : f.node(kAXWindowAttribute))?.frame }) {
            if let hit = checkNode(f) { return hit }
            if let p = f.parent, let hit = checkNode(p) { return hit }
        }

        // Fast path 2: breadth-first walk of target windows bounded by maxNodes & budgetMs
        let roots = role == "AXApplication" ? allWindows : [self]
        var queue = roots.filter { window in AXTextVerifier.isOn(screen) { window.frame } }
        var head = 0
        while head < queue.count && checked < maxNodes {
            if checked > 16 && CFAbsoluteTimeGetCurrent() >= deadline { break }
            let node = queue[head]
            head += 1
            if let hit = checkNode(node) { return hit }
            if queue.count < maxNodes {
                queue.append(contentsOf: node.children)
            }
        }

        let elapsed = (CFAbsoluteTimeGetCurrent() - start) * 1000.0
        return AXVerificationResult(
            verified: false,
            matchedText: nil,
            matchedRole: nil,
            elapsedMs: elapsed,
            nodesChecked: checked
        )
    }
}

/// Outcome of a post-action Accessibility `expected_text` verification check.
public struct AXVerificationResult: Equatable, Sendable {
    public let verified: Bool
    public let matchedText: String?
    public let matchedRole: String?
    public let elapsedMs: Double
    public let nodesChecked: Int

    public init(
        verified: Bool,
        matchedText: String?,
        matchedRole: String? = nil,
        elapsedMs: Double = 0,
        nodesChecked: Int = 0
    ) {
        self.verified = verified
        self.matchedText = matchedText
        self.matchedRole = matchedRole
        self.elapsedMs = elapsedMs
        self.nodesChecked = nodesChecked
    }
}

/// Pure, testable matching & polling helpers for `<2 ms` AX `expected_text` post-click verification.
public enum AXTextVerifier {
    /// Where to look: in which app, and with a `screen` only in its windows there.
    public struct Place: Equatable, Sendable {
        public let app: pid_t?
        public let screen: CGRect?
    }

    /// A window belongs to the screen its middle is on. One that doesn't say where it is belongs to none.
    static func isOn(_ screen: CGRect?, _ frame: () -> CGRect?) -> Bool {
        guard let screen else { return true }
        return frame().map { screen.contains(CGPoint(x: $0.midX, y: $0.midY)) } ?? false
    }

    public static func roleMatches(actual: String, expected: String) -> Bool {
        let exp = expected.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !exp.isEmpty else { return true }
        let act = actual.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if act == exp { return true }
        let actShort = act.hasPrefix("ax") ? String(act.dropFirst(2)) : act
        let expShort = exp.hasPrefix("ax") ? String(exp.dropFirst(2)) : exp
        return actShort == expShort
    }

    public static func matchSubstring(needle: String, candidates: [String?]) -> String? {
        let q = needle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return "" }
        for case let c? in candidates {
            let trimmed = c.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty { continue }
            if trimmed.range(of: q, options: [.caseInsensitive, .diacriticInsensitive]) != nil {
                return String(trimmed.prefix(200))
            }
        }
        return nil
    }

    /// Match against an in-memory snapshot of `(role, title, label, value)` tuples (pure & deterministic for tests).
    public static func matchSnapshot(
        expectedText: String,
        expectedRole: String? = nil,
        nodes: [(role: String, title: String?, label: String?, value: String?)]
    ) -> AXVerificationResult {
        let start = CFAbsoluteTimeGetCurrent()
        let needle = expectedText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !needle.isEmpty else {
            return AXVerificationResult(verified: true, matchedText: "", matchedRole: nil, elapsedMs: 0, nodesChecked: 0)
        }
        var checked = 0
        for n in nodes {
            checked += 1
            if let reqRole = expectedRole, !reqRole.isEmpty, !roleMatches(actual: n.role, expected: reqRole) {
                continue
            }
            if let matched = matchSubstring(needle: needle, candidates: [n.title, n.label, n.value]) {
                let elapsed = (CFAbsoluteTimeGetCurrent() - start) * 1000.0
                return AXVerificationResult(
                    verified: true,
                    matchedText: matched,
                    matchedRole: n.role.isEmpty ? nil : n.role,
                    elapsedMs: elapsed,
                    nodesChecked: checked
                )
            }
        }
        let elapsed = (CFAbsoluteTimeGetCurrent() - start) * 1000.0
        return AXVerificationResult(
            verified: false,
            matchedText: nil,
            matchedRole: nil,
            elapsedMs: elapsed,
            nodesChecked: checked
        )
    }

    /// Run an immediate `<2 ms` AX verification pass against `app`, optionally polling up to
    /// `timeoutMs` if the first pass has not matched yet.
    public static func verify(
        app: AXNode?,
        on screen: CGRect? = nil,
        expectedText: String,
        expectedRole: String? = nil,
        timeoutMs: Int = 0,
        maxNodes: Int = 600
    ) -> AXVerificationResult {
        let start = CFAbsoluteTimeGetCurrent()
        guard let app else {
            return AXVerificationResult(
                verified: false,
                matchedText: nil,
                matchedRole: nil,
                elapsedMs: (CFAbsoluteTimeGetCurrent() - start) * 1000.0,
                nodesChecked: 0
            )
        }
        let first = app.verifyExpectedText(expectedText, on: screen, expectedRole: expectedRole, maxNodes: maxNodes, budgetMs: 2.0)
        if first.verified || timeoutMs <= 0 {
            return first
        }
        let deadline = start + Double(timeoutMs) / 1000.0
        var totalChecked = first.nodesChecked
        while CFAbsoluteTimeGetCurrent() < deadline {
            usleep(20_000)
            let pass = app.verifyExpectedText(expectedText, on: screen, expectedRole: expectedRole, maxNodes: maxNodes, budgetMs: 2.0)
            totalChecked += pass.nodesChecked
            if pass.verified {
                return AXVerificationResult(
                    verified: true,
                    matchedText: pass.matchedText,
                    matchedRole: pass.matchedRole,
                    elapsedMs: (CFAbsoluteTimeGetCurrent() - start) * 1000.0,
                    nodesChecked: totalChecked
                )
            }
        }
        return AXVerificationResult(
            verified: false,
            matchedText: nil,
            matchedRole: nil,
            elapsedMs: (CFAbsoluteTimeGetCurrent() - start) * 1000.0,
            nodesChecked: totalChecked
        )
    }
}

public enum AXPermission {
    public static var trusted: Bool { AXIsProcessTrusted() }

    /// Shows the system prompt only when `prompt` is true.
    public static func check(prompt: Bool) -> Bool {
        let key = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        return AXIsProcessTrustedWithOptions([key: prompt] as CFDictionary)
    }
}

/// Finding running apps by name or bundle id.
public enum Apps {
    public static func find(_ nameOrBundle: String) -> NSRunningApplication? { copies(of: nameOrBundle).first }

    /// Every running copy of it. A number is one of them, by its process.
    static func copies(of nameOrBundle: String) -> [NSRunningApplication] {
        let q = nameOrBundle.lowercased()
        guard !q.isEmpty else { return [] }
        if let pid = pid_t(q) { return [NSRunningApplication(processIdentifier: pid)].compactMap(\.self) }
        let apps = NSWorkspace.shared.runningApplications
        let byID = apps.filter { $0.bundleIdentifier?.lowercased() == q }
        if !byID.isEmpty { return byID }
        let byName = apps.filter { sameName($0.localizedName, q) }
        return byName.isEmpty ? apps.filter { sameName($0.executableURL?.lastPathComponent, q) } : byName
    }

    /// Program names match in any letter case, with or without spaces: "control center" is "ControlCenter".
    static func sameName(_ name: String?, _ query: String) -> Bool {
        guard let name else { return false }
        return squash(name) == squash(query)
    }

    private static func squash(_ s: String) -> String { s.lowercased().filter { !$0.isWhitespace } }

    static let xdive = "ai.xdive.app"

    /// This program, or a running copy of xDive.
    static func isXdive(_ pid: pid_t) -> Bool {
        pid == getpid() || NSRunningApplication(processIdentifier: pid)?.bundleIdentifier == xdive
    }

    /// The same for the app at this place on the disk.
    static func isXdive(at url: URL?) -> Bool {
        guard let url else { return false }
        return url.standardizedFileURL == Bundle.main.bundleURL.standardizedFileURL || Bundle(url: url)?.bundleIdentifier == xdive
    }

    /// The Dock and its helpers: the menu of an icon is drawn by one of them (seen on macOS 15.7). By the program, because macOS
    /// doesn't always name the Dock among the running apps.
    static func isDock(_ pid: pid_t) -> Bool { SecureFieldMask.processPath(pid)?.hasPrefix("/System/Library/CoreServices/Dock.app/") == true }

    public static var frontmost: NSRunningApplication? { NSWorkspace.shared.frontmostApplication }

    /// The app that owns the on-screen window under a global point.
    public static func pidAt(_ p: CGPoint, excluding: Set<pid_t> = []) -> pid_t? {
        guard let info = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
            return nil
        }
        for w in info {
            guard let layer = w[kCGWindowLayer as String] as? Int, layer == 0,
                let pid = w[kCGWindowOwnerPID as String] as? pid_t, !excluding.contains(pid),
                let b = w[kCGWindowBounds as String] as? [String: CGFloat]
            else { continue }
            let r = CGRect(x: b["X"] ?? 0, y: b["Y"] ?? 0, width: b["Width"] ?? 0, height: b["Height"] ?? 0)
            if r.contains(p) { return pid }
        }
        return nil
    }
}
