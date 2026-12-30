import Foundation
import SQLite3
import XdiveCore

/// Resolved real-world session metadata read strictly read-only (`SQLITE_OPEN_READONLY`)
/// from open-DATA `title_sources` (`agent-harnesses.json`).
public struct HarnessSessionMetadata: Equatable, Sendable {
    public let title: String?
    public let harnessID: String?
    public let model: String?
    public let isSubagent: Bool
    public let isIdleInHarness: Bool
    public let priority: Int

    public init(
        title: String?,
        harnessID: String?,
        model: String?,
        isSubagent: Bool = false,
        isIdleInHarness: Bool = false,
        priority: Int = 0
    ) {
        self.title = title
        self.harnessID = harnessID
        self.model = model
        self.isSubagent = isSubagent
        self.isIdleInHarness = isIdleInHarness
        self.priority = priority
    }
}

/// Off-main-thread, read-only (`SQLITE_OPEN_READONLY`, `50ms` busy timeout) session metadata
/// resolver driven by `agent-harnesses.json` `title_sources`.
///
/// Maps native session/conversation UUIDs to the exact sidebar thread title, outer harness
/// (`t3-code`, `codex`, `claude-code`, etc.), and active model (`gemini-4-neon`, `claude-...`,
/// `gpt-...`), including inheriting parent thread metadata for child subagents so zero live
/// peers show cryptic internal brain titles or missing 3-icon `[Avatar] ⫘ [Harness] ⫘ [Model]` badges.
public final class HarnessSessionMetadataResolver: @unchecked Sendable {
    public static let shared = HarnessSessionMetadataResolver()

    private struct SourceSpec {
        let id: String
        let kind: String
        let dbPath: String?
        let dbGlob: String?
        let fallbackGlob: String?
        let query: String?
        let harnessID: String?
        let priority: Int
    }

    private let lock = NSLock()
    private var lastRefresh: Date = .distantPast
    private var isRefreshing: Bool = false
    private var cache: [String: HarnessSessionMetadata] = [:]
    /// Since when each AI on the list is there.
    private var here: [String: Date] = [:]
    private let ttl: TimeInterval
    private let rest: TimeInterval
    private let load: @Sendable () -> [String: HarnessSessionMetadata]

    /// A program's database can be many gigabytes, and all of its titles are read each time. So they are read every `ttl` only
    /// while somebody came in the last minute, whose chat often gets its title a little later, and every `rest` otherwise.
    public init(ttl: TimeInterval = 6, rest: TimeInterval = 30,
                load: (@Sendable () -> [String: HarnessSessionMetadata])? = nil) {
        (self.ttl, self.rest, self.load) = (ttl, rest, load ?? { Self.loadAllMetadata(homeDir: NSHomeDirectory()) })
    }

    /// Returns the latest cached snapshot immediately (never blocks the caller) and kicks off
    /// a background refresh when one is due for these AIs.
    public func currentSnapshotAndRefreshIfNeeded(
        for ids: [String], now: Date = Date(),
        onUpdated: (@Sendable ([String: HarnessSessionMetadata]) -> Void)? = nil
    ) -> [String: HarnessSessionMetadata] {
        let shouldStart: Bool
        let current: [String: HarnessSessionMetadata]
        lock.lock()
        current = cache
        here = Dictionary(ids.map { ($0, here[$0] ?? now) }, uniquingKeysWith: { first, _ in first })
        let somebodyIsNew = here.values.contains { now.timeIntervalSince($0) < 60 }
        if !isRefreshing && now.timeIntervalSince(lastRefresh) >= (somebodyIsNew ? ttl : rest) {
            isRefreshing = true
            shouldStart = true
        } else {
            shouldStart = false
        }
        lock.unlock()

        if shouldStart {
            Task.detached(priority: .utility) { [weak self] in
                guard let self else { return }
                let fresh = self.load()
                self.lock.lock()
                self.cache = fresh
                self.lastRefresh = max(now, Date())
                self.isRefreshing = false
                self.lock.unlock()
                if !fresh.isEmpty {
                    onUpdated?(fresh)
                }
            }
        }
        return current
    }

    /// Synchronous read for tests or explicit off-main-thread callers.
    public func refreshSync(homeDir: String = NSHomeDirectory()) -> [String: HarnessSessionMetadata] {
        let fresh = Self.loadAllMetadata(homeDir: homeDir)
        lock.lock()
        cache = fresh
        lastRefresh = Date()
        isRefreshing = false
        lock.unlock()
        return fresh
    }

    /// Enriches an array of `ActorSeen` with authoritative harness, model, and session thread title
    /// from the open-DATA metadata snapshot.
    public static func enrich(
        _ actors: [ActorSeen],
        using snapshot: [String: HarnessSessionMetadata]
    ) -> [ActorSeen] {
        guard !snapshot.isEmpty else { return actors }
        return actors.map { actor in
            guard let meta = lookup(for: actor, in: snapshot) else { return actor }
            var next = actor
            if let title = meta.title, !title.isEmpty {
                next.sessionTitle = meta.isSubagent ? "↳ \(title)" : title
            }
            if let harness = meta.harnessID, !harness.isEmpty {
                next.harnessId = harness
                // Keep `provider` aligned with the outer harness when it was only an inner ACP transport.
                if next.provider == nil || next.provider?.lowercased() == "antigravity" {
                    next.provider = harness
                }
            }
            if let model = meta.model, !model.isEmpty {
                next.model = model
            }
            if meta.isSubagent && meta.isIdleInHarness && !next.speaking {
                next.on_call = false
            }
            return next
        }
    }

    private static func lookup(
        for actor: ActorSeen,
        in snapshot: [String: HarnessSessionMetadata]
    ) -> HarnessSessionMetadata? {
        var keys: [String] = []
        if let sid = actor.sessionId?.trimmingCharacters(in: .whitespacesAndNewlines), !sid.isEmpty {
            keys.append(sid.lowercased())
        }
        let trimmedID = actor.id.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedID.isEmpty {
            keys.append(trimmedID.lowercased())
            if let colon = trimmedID.lastIndex(of: ":") {
                let tail = String(trimmedID[trimmedID.index(after: colon)...]).lowercased()
                if !tail.isEmpty { keys.append(tail) }
            }
        }
        if let ck = actor.canonicalKey?.trimmingCharacters(in: .whitespacesAndNewlines), !ck.isEmpty {
            keys.append(ck.lowercased())
            if let colon = ck.lastIndex(of: ":") {
                let tail = String(ck[ck.index(after: colon)...]).lowercased()
                if !tail.isEmpty { keys.append(tail) }
            }
        }
        for key in keys {
            if let hit = snapshot[key] {
                return hit
            }
        }
        return nil
    }

    // MARK: - Open-DATA `title_sources` Loader & Read-Only SQLite Runner

    private static func loadAllMetadata(homeDir: String) -> [String: HarnessSessionMetadata] {
        let sources = loadTitleSources(homeDir: homeDir)
        var byKey: [String: HarnessSessionMetadata] = [:]
        var parentByChild: [String: String] = [:]
        var idleChildren = Set<String>()

        for src in sources where src.kind == "sqlite_ro" {
            guard let sql = src.query, !sql.isEmpty else { continue }
            var paths: [String] = []
            if let dbPath = src.dbPath {
                let expanded = dbPath.replacingOccurrences(of: "{home}", with: homeDir)
                if FileManager.default.fileExists(atPath: expanded) {
                    paths.append(expanded)
                }
            }
            if let glob = src.dbGlob {
                paths.append(contentsOf: expandSimpleGlob(glob.replacingOccurrences(of: "{home}", with: homeDir)))
            }
            if paths.isEmpty, let fb = src.fallbackGlob {
                paths.append(contentsOf: expandSimpleGlob(fb.replacingOccurrences(of: "{home}", with: homeDir)))
            }

            for path in paths {
                let rows = querySQLiteReadOnly(path: path, sql: sql)
                for row in rows {
                    let keyCandidates = [
                        row["provider_thread_id"],
                        row["conversation_id"],
                        row["thread_id"],
                        row["id"],
                    ]
                    .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .filter { !$0.isEmpty }
                    guard !keyCandidates.isEmpty else { continue }

                    let parentID = row["parent_conversation_id"]?
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                        .lowercased()
                    let statusRaw = row["status"]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                    let isIdle = statusRaw.uppercased().contains("IDLE")
                        || statusRaw.lowercased() == "stopped"
                        || statusRaw.lowercased() == "completed"

                    if let parentID, !parentID.isEmpty {
                        for k in keyCandidates {
                            parentByChild[k.lowercased()] = parentID
                            if isIdle {
                                idleChildren.insert(k.lowercased())
                            }
                        }
                    }

                    let cleanTitle = sanitizeTitle(row["title"])
                    let harness = nonEmpty(row["harness_id"]) ?? nonEmpty(src.harnessID)
                    let model = nonEmpty(row["model"])
                    guard cleanTitle != nil || harness != nil || model != nil else { continue }

                    for rawKey in keyCandidates {
                        let k = rawKey.lowercased()
                        let existing = byKey[k]
                        if existing == nil || src.priority >= existing!.priority {
                            byKey[k] = HarnessSessionMetadata(
                                title: cleanTitle ?? existing?.title,
                                harnessID: harness ?? existing?.harnessID,
                                model: model ?? existing?.model,
                                isSubagent: (parentID?.isEmpty == false) || (existing?.isSubagent ?? false),
                                isIdleInHarness: isIdle,
                                priority: src.priority
                            )
                        }
                    }
                }
            }
        }

        // Propagate parent thread metadata (real T3 sidebar title, harness, model) down to child subagents
        // so subagents never appear nameless or missing their 3-icon `[Avatar] ⫘ [Harness] ⫘ [Model]` stack.
        for (childKey, parentKey) in parentByChild {
            guard let parentMeta = byKey[parentKey] else { continue }
            let existing = byKey[childKey]
            let resolvedTitle = nonEmpty(existing?.title) ?? parentMeta.title
            byKey[childKey] = HarnessSessionMetadata(
                title: resolvedTitle,
                harnessID: parentMeta.harnessID ?? existing?.harnessID,
                model: parentMeta.model ?? existing?.model,
                isSubagent: true,
                isIdleInHarness: idleChildren.contains(childKey),
                priority: max(existing?.priority ?? 0, parentMeta.priority - 1)
            )
        }

        return byKey
    }

    private static func loadTitleSources(homeDir: String) -> [SourceSpec] {
        var candidates: [String] = []
        if let resPath = Bundle.main.resourcePath {
            candidates.append("\(resPath)/brain/tools/route-model-calls/read-data/agent-harnesses.json")
        }
        candidates.append("\(homeDir)/dev/xdive/tools/route-model-calls/read-data/agent-harnesses.json")
        candidates.append("\(homeDir)/dev/tool-registry/tools/route-model-calls/read-data/agent-harnesses.json")

        for path in candidates {
            guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let arr = obj["title_sources"] as? [[String: Any]],
                  !arr.isEmpty else {
                continue
            }
            return arr.compactMap { item in
                guard let id = item["id"] as? String,
                      let kind = item["kind"] as? String else { return nil }
                return SourceSpec(
                    id: id,
                    kind: kind,
                    dbPath: item["db_path"] as? String,
                    dbGlob: item["db_glob"] as? String,
                    fallbackGlob: item["fallback_glob"] as? String,
                    query: item["query"] as? String,
                    harnessID: item["harness_id"] as? String,
                    priority: (item["priority"] as? Int) ?? 50
                )
            }
        }
        return []
    }

    private static func querySQLiteReadOnly(path: String, sql: String) -> [[String: String]] {
        var db: OpaquePointer?
        // A write-ahead database whose app closed cleanly has no `-wal` file, and a read-only open cannot
        // create one, so every query failed. Nothing is writing it then: read it as it stands.
        let settled = !FileManager.default.fileExists(atPath: path + "-wal")
        let uri = URL(fileURLWithPath: path).absoluteString + (settled ? "?immutable=1" : "")
        let flags = SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX | SQLITE_OPEN_URI
        guard sqlite3_open_v2(uri, &db, flags, nil) == SQLITE_OK, let db else {
            if let db { sqlite3_close(db) }
            return []
        }
        defer { sqlite3_close(db) }
        sqlite3_busy_timeout(db, 50)

        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            return []
        }
        defer { sqlite3_finalize(stmt) }

        let colCount = Int(sqlite3_column_count(stmt))
        let colNames: [String] = (0..<colCount).map { idx in
            if let cStr = sqlite3_column_name(stmt, Int32(idx)) {
                return String(cString: cStr)
            }
            return "col_\(idx)"
        }

        var rows: [[String: String]] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            var row: [String: String] = [:]
            row.reserveCapacity(colCount)
            for idx in 0..<colCount {
                if let ptr = sqlite3_column_text(stmt, Int32(idx)) {
                    let len = Int(sqlite3_column_bytes(stmt, Int32(idx)))
                    if len > 0 {
                        let data = Data(bytes: ptr, count: len)
                        if let str = String(data: data, encoding: .utf8) {
                            row[colNames[idx]] = str
                        }
                    }
                }
            }
            rows.append(row)
        }
        return rows
    }

    private static func expandSimpleGlob(_ pattern: String) -> [String] {
        guard pattern.contains("*") else {
            return FileManager.default.fileExists(atPath: pattern) ? [pattern] : []
        }
        let fm = FileManager.default
        let parts = pattern.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        var current: [String] = pattern.hasPrefix("/") ? ["/"] : ["."]
        for part in parts {
            var next: [String] = []
            if part.contains("*") {
                let comps = part.split(separator: "*", maxSplits: 1, omittingEmptySubsequences: false)
                let prefix = comps.first.map(String.init) ?? ""
                let suffix = comps.count > 1 ? String(comps[1]) : ""
                for dir in current {
                    guard let entries = try? fm.contentsOfDirectory(atPath: dir) else { continue }
                    for name in entries where name.hasPrefix(prefix) && name.hasSuffix(suffix) {
                        next.append(dir == "/" ? "/\(name)" : "\(dir)/\(name)")
                    }
                }
            } else {
                for dir in current {
                    let cand = dir == "/" ? "/\(part)" : "\(dir)/\(part)"
                    if fm.fileExists(atPath: cand) {
                        next.append(cand)
                    }
                }
            }
            current = next
            if current.isEmpty { break }
        }
        return current
    }

    private static func nonEmpty(_ raw: String?) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }

    private static func sanitizeTitle(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let normalized = raw.replacingOccurrences(of: "\\n", with: "\n")
        guard let firstLine = normalized
            .components(separatedBy: .newlines)
            .map({ $0.trimmingCharacters(in: .whitespacesAndNewlines) })
            .first(where: { !$0.isEmpty }) else {
            return nil
        }
        let stripped = firstLine.drop(while: { $0 == "#" }).trimmingCharacters(in: .whitespacesAndNewlines)
        let collapsed = stripped.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
        guard !collapsed.isEmpty else { return nil }
        if collapsed.count > 96 {
            return String(collapsed.prefix(95)).trimmingCharacters(in: .whitespaces) + "…"
        }
        return collapsed
    }
}
