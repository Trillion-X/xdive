import Combine
import Foundation

/// Match criteria for one generic protected app/window policy rule (`~/.xdive/window-policy.json`).
public struct WindowPolicyMatch: Codable, Equatable, Sendable {
    public var bundleID: String?
    public var app: String?
    public var windowTitle: String?
    public var windowID: UInt64?
    public var category: String?

    enum CodingKeys: String, CodingKey {
        case bundleID = "bundle_id"
        case app
        case windowTitle = "window_title"
        case windowID = "window_id"
        case category
    }

    public init(
        bundleID: String? = nil,
        app: String? = nil,
        windowTitle: String? = nil,
        windowID: UInt64? = nil,
        category: String? = nil
    ) {
        self.bundleID = bundleID
        self.app = app
        self.windowTitle = windowTitle
        self.windowID = windowID
        self.category = category
    }
}

public enum WindowSeePolicy: String, Codable, Equatable, Sendable, CaseIterable {
    case allow
    case hide
}

public enum WindowActPolicy: String, Codable, Equatable, Sendable, CaseIterable {
    case allow
    case ask
    case block
}

/// One user-configurable rule in `~/.xdive/window-policy.json`.
public struct WindowPolicyRule: Codable, Equatable, Identifiable, Sendable {
    public var id: String
    public var label: String
    public var match: WindowPolicyMatch
    public var actorScope: String
    public var see: WindowSeePolicy
    public var act: WindowActPolicy

    enum CodingKeys: String, CodingKey {
        case id
        case label
        case match
        case actorScope = "actor_scope"
        case see
        case act
    }

    public init(
        id: String,
        label: String,
        match: WindowPolicyMatch,
        actorScope: String = "*",
        see: WindowSeePolicy = .allow,
        act: WindowActPolicy = .allow
    ) {
        self.id = id
        self.label = label
        self.match = match
        self.actorScope = actorScope
        self.see = see
        self.act = act
    }
}

public struct WindowPolicyDocument: Codable, Equatable, Sendable {
    public var version: Int
    public var rules: [WindowPolicyRule]

    public init(version: Int = 1, rules: [WindowPolicyRule]) {
        self.version = version
        self.rules = rules
    }

    /// Starter DATA matching `crates/xdive-service/read-data/window-policy.json`.
    public static let starter = WindowPolicyDocument(
        version: 1,
        rules: [
            WindowPolicyRule(
                id: "password-managers",
                label: "Password managers",
                match: WindowPolicyMatch(category: "password_managers"),
                actorScope: "*",
                see: .hide,
                act: .block
            ),
            WindowPolicyRule(
                id: "guest-xdive",
                label: "xDive (remote guests)",
                match: WindowPolicyMatch(bundleID: "ai.xdive.app", app: "xDive"),
                actorScope: "guest",
                see: .hide,
                act: .block
            ),
            WindowPolicyRule(
                id: "owner-ai-xdive",
                label: "xDive",
                match: WindowPolicyMatch(bundleID: "ai.xdive.app", app: "xDive"),
                actorScope: "owner_ai",
                see: .allow,
                act: .allow
            ),
        ]
    )
}

public struct WindowPolicyTarget: Equatable, Sendable {
    public var bundleID: String?
    public var app: String?
    public var windowTitle: String?
    public var windowID: UInt64?
    public var categories: [String]

    public init(
        bundleID: String? = nil,
        app: String? = nil,
        windowTitle: String? = nil,
        windowID: UInt64? = nil,
        categories: [String] = []
    ) {
        self.bundleID = bundleID
        self.app = app
        self.windowTitle = windowTitle
        self.windowID = windowID
        self.categories = categories
    }
}

public struct WindowPolicyDecision: Equatable, Sendable {
    public var see: WindowSeePolicy
    public var act: WindowActPolicy
    public var ruleID: String?
    public var ruleLabel: String?

    public init(see: WindowSeePolicy, act: WindowActPolicy, ruleID: String? = nil, ruleLabel: String? = nil) {
        self.see = see
        self.act = act
        self.ruleID = ruleID
        self.ruleLabel = ruleLabel
    }
}

public enum WindowPolicyEvaluator {
    private static func norm(_ value: String?) -> String {
        (value ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    private static func isWildcard(_ value: String) -> Bool {
        let t = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return t.isEmpty || t == "*" || t.caseInsensitiveCompare("all") == .orderedSame
    }

    private static func actorSpecificity(scope: String, actorScope: String) -> Int? {
        if isWildcard(scope) { return 1 }
        let s = norm(scope)
        let a = norm(actorScope)
        if s == a { return 3 }
        if !a.isEmpty && a.contains(s) { return 2 }
        return nil
    }

    private static func matchSpecificity(_ spec: WindowPolicyMatch, target: WindowPolicyTarget) -> Int? {
        let hasTitle = !norm(spec.windowTitle).isEmpty
        let hasBundle = !norm(spec.bundleID).isEmpty
        let hasApp = !norm(spec.app).isEmpty
        let hasCategory = !norm(spec.category).isEmpty
        let hasAny = spec.windowID != nil || hasTitle || hasBundle || hasApp || hasCategory
        if !hasAny { return 1 }

        if let wid = spec.windowID, target.windowID != wid { return nil }
        if hasTitle {
            let needle = norm(spec.windowTitle)
            if !norm(target.windowTitle).contains(needle) { return nil }
        }
        if hasBundle || hasApp {
            let bundleOK = hasBundle && norm(target.bundleID) == norm(spec.bundleID)
            let appOK = hasApp && norm(target.app) == norm(spec.app)
            if !(bundleOK || appOK) { return nil }
        }
        if hasCategory {
            let needle = norm(spec.category)
            if !target.categories.contains(where: { norm($0) == needle }) { return nil }
        }

        if spec.windowID != nil { return 6 }
        if hasTitle { return 5 }
        if hasBundle { return 4 }
        if hasApp { return 3 }
        return 2
    }

    /// Evaluates the most specific matching rule for `target` and `actorScope`.
    /// Specific bundle/app/window rules always override broader category rules (such as `password_managers`).
    public static func evaluate(
        _ doc: WindowPolicyDocument,
        target: WindowPolicyTarget,
        actorScope: String
    ) -> WindowPolicyDecision {
        var bestRank: (Int, Int, Int)?
        var bestRule: WindowPolicyRule?

        for (index, rule) in doc.rules.enumerated() {
            guard let mRank = matchSpecificity(rule.match, target: target),
                  let aRank = actorSpecificity(scope: rule.actorScope, actorScope: actorScope) else {
                continue
            }
            let rank = (mRank, aRank, index)
            if let current = bestRank {
                if rank > current {
                    bestRank = rank
                    bestRule = rule
                }
            } else {
                bestRank = rank
                bestRule = rule
            }
        }

        guard let rule = bestRule else {
            return WindowPolicyDecision(see: .allow, act: .allow)
        }
        return WindowPolicyDecision(see: rule.see, act: rule.act, ruleID: rule.id, ruleLabel: rule.label)
    }
}

/// Thread-safe store backing `~/.xdive/window-policy.json` (shared by Capture, Executor, HostControlDoor, ScreenKeepOut, and Settings).
public final class WindowPolicyStore: ObservableObject, @unchecked Sendable {
    public static let shared = WindowPolicyStore()
    public static let didChangeNotification = Notification.Name("ai.xdive.windowPolicyDidChange")

    private let lock = NSLock()
    private let fileURL: URL
    private var lastModified: Date?
    private var currentDoc: WindowPolicyDocument

    @Published public private(set) var document: WindowPolicyDocument
    @Published public private(set) var lastSaveError: String?

    public static func defaultURL() -> URL {
        if let env = ProcessInfo.processInfo.environment["XDIVE_WINDOW_POLICY_PATH"], !env.isEmpty {
            return URL(fileURLWithPath: env)
        }
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".xdive", isDirectory: true)
            .appendingPathComponent("window-policy.json")
    }

    public init(fileURL: URL = WindowPolicyStore.defaultURL(), initial: WindowPolicyDocument? = nil) {
        self.fileURL = fileURL
        let loaded = initial ?? Self.readFile(at: fileURL) ?? .starter
        self.currentDoc = loaded
        self.document = loaded
        self.lastModified = Self.mtime(of: fileURL)
    }

    public var current: WindowPolicyDocument {
        reloadIfChanged()
        return lock.withLock { currentDoc }
    }

    public func reloadIfChanged() {
        let diskMtime = Self.mtime(of: fileURL)
        let shouldRead: Bool = lock.withLock {
            if diskMtime == lastModified { return false }
            lastModified = diskMtime
            return true
        }
        guard shouldRead else { return }
        let loaded = Self.readFile(at: fileURL) ?? .starter
        updateInMemory(loaded, notify: true)
    }

    public func applyRemote(_ doc: WindowPolicyDocument) {
        lock.withLock { lastModified = Self.mtime(of: fileURL) }
        updateInMemory(doc, notify: true)
    }

    public func evaluate(target: WindowPolicyTarget, actorScope: String = "owner_ai") -> WindowPolicyDecision {
        WindowPolicyEvaluator.evaluate(current, target: target, actorScope: actorScope)
    }

    public func maySee(target: WindowPolicyTarget, actorScope: String = "owner_ai") -> Bool {
        evaluate(target: target, actorScope: actorScope).see == .allow
    }

    public func upsert(_ rule: WindowPolicyRule) {
        var next = current
        if let idx = next.rules.firstIndex(where: { $0.id == rule.id }) {
            next.rules[idx] = rule
        } else {
            next.rules.append(rule)
        }
        persist(next)
    }

    /// Whether somebody's own AIs see xDive's windows.
    public func letOwnAIsSee(_ bundleID: String, _ see: Bool) {
        let id = "owner-ai-xdive"
        var rule = current.rules.first { $0.id == id } ?? WindowPolicyRule(
            id: id, label: "xDive", match: WindowPolicyMatch(bundleID: bundleID, app: "xDive"), actorScope: "owner_ai", see: .hide, act: .allow
        )
        guard rule.see != (see ? .allow : .hide) || !current.rules.contains(where: { $0.id == id }) else { return }
        rule.see = see ? .allow : .hide
        upsert(rule)
    }

    /// A choice from before there was a policy moves into it, once. From then on only the policy knows it.
    public func takeOver(_ key: String, from old: UserDefaults, for bundleID: String) {
        guard let see = old.object(forKey: key) as? Bool else { return }
        letOwnAIsSee(bundleID, see)
        if lastSaveError == nil { old.removeObject(forKey: key) }
    }

    public func remove(id: String) {
        var next = current
        next.rules.removeAll { $0.id == id }
        persist(next)
    }

    public func reset() {
        persist(.starter)
    }

    private func persist(_ next: WindowPolicyDocument) {
        var saveErr: String? = nil
        do {
            let dir = fileURL.deletingLastPathComponent()
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let data = try encoder.encode(next)
            try data.write(to: fileURL, options: .atomic)
            lock.withLock { lastModified = Self.mtime(of: fileURL) }
        } catch {
            saveErr = error.localizedDescription
        }
        if Thread.isMainThread {
            self.lastSaveError = saveErr
        } else {
            DispatchQueue.main.async { [weak self] in self?.lastSaveError = saveErr }
        }
        updateInMemory(next, notify: true)
    }

    private func updateInMemory(_ next: WindowPolicyDocument, notify: Bool) {
        let changed: Bool = lock.withLock {
            if currentDoc == next { return false }
            currentDoc = next
            return true
        }
        guard changed else { return }
        if Thread.isMainThread {
            self.document = next
            if notify { NotificationCenter.default.post(name: Self.didChangeNotification, object: self) }
        } else {
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.document = next
                if notify { NotificationCenter.default.post(name: Self.didChangeNotification, object: self) }
            }
        }
    }

    private static func readFile(at url: URL) -> WindowPolicyDocument? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(WindowPolicyDocument.self, from: data)
    }

    private static func mtime(of url: URL) -> Date? {
        (try? FileManager.default.attributesOfItem(atPath: url.path)[.modificationDate]) as? Date
    }
}
