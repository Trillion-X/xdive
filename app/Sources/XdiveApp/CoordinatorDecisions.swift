import AppKit
import Foundation
import XdiveClient
import XdiveCore

/// One actionable button/option on a pending Coordinator decision card.
struct CoordinatorDecisionChoice: Identifiable, Codable, Equatable, Sendable {
    var id: String
    var label: String
    var kind: String
    var variant: String?
    var shortcut: String?

    init(
        id: String,
        label: String,
        kind: String = "custom",
        variant: String? = nil,
        shortcut: String? = nil
    ) {
        self.id = id
        self.label = label
        self.kind = kind
        self.variant = variant
        self.shortcut = shortcut
    }

    static let defaultChoices: [CoordinatorDecisionChoice] = [
        CoordinatorDecisionChoice(id: "approve", label: "Approve", kind: "approve", variant: "primary", shortcut: "Enter"),
        CoordinatorDecisionChoice(id: "dismiss", label: "Hold", kind: "dismiss", variant: "secondary", shortcut: "Esc"),
    ]

    /// True when this choice should render with the primary brand accent fill.
    var isPrimaryAction: Bool {
        let v = variant?.lowercased() ?? ""
        let k = kind.lowercased()
        return v == "primary" || k == "approve" || id.lowercased() == "approve"
    }

    static func parse(_ raw: Any) -> CoordinatorDecisionChoice? {
        if let str = raw as? String {
            let trimmed = str.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return nil }
            let slug = trimmed.lowercased().replacingOccurrences(of: " ", with: "_")
            let kind = (slug == "approve" || slug == "allow" || slug == "yes") ? "approve" : slug
            return CoordinatorDecisionChoice(
                id: slug,
                label: trimmed,
                kind: kind,
                variant: kind == "approve" ? "primary" : "secondary"
            )
        }
        guard let dict = raw as? [String: Any] else { return nil }
        let rawID = (dict["id"] as? String)
            ?? (dict["choice_id"] as? String)
            ?? (dict["value"] as? String)
            ?? ""
        let rawLabel = (dict["label"] as? String)
            ?? (dict["title"] as? String)
            ?? (dict["text"] as? String)
            ?? rawID
        let id = rawID.trimmingCharacters(in: .whitespacesAndNewlines)
        let label = rawLabel.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !id.isEmpty || !label.isEmpty else { return nil }
        let finalID = id.isEmpty ? label.lowercased().replacingOccurrences(of: " ", with: "_") : id
        let finalLabel = label.isEmpty ? finalID : label
        let kind = ((dict["kind"] as? String) ?? finalID).trimmingCharacters(in: .whitespacesAndNewlines)
        let variant = (dict["variant"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let shortcut = (dict["shortcut"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        return CoordinatorDecisionChoice(
            id: finalID,
            label: finalLabel,
            kind: kind.isEmpty ? "custom" : kind,
            variant: variant?.isEmpty == true ? nil : variant,
            shortcut: shortcut?.isEmpty == true ? nil : shortcut
        )
    }
}

/// Live pending decision surfaced by the Coordinator (`GET /api/decisions`).
struct CoordinatorDecisionItem: Identifiable, Equatable, Sendable {
    var id: String
    var itemID: String?
    var title: String
    var summary: String
    var madeBy: String?
    var workerID: String?
    var status: String
    var chosenID: String?
    var choices: [CoordinatorDecisionChoice]
    var proofURL: URL?
    var createdAt: String?

    init(
        id: String,
        itemID: String? = nil,
        title: String,
        summary: String = "",
        madeBy: String? = nil,
        workerID: String? = nil,
        status: String = "pending",
        chosenID: String? = nil,
        choices: [CoordinatorDecisionChoice] = CoordinatorDecisionChoice.defaultChoices,
        proofURL: URL? = nil,
        createdAt: String? = nil
    ) {
        self.id = id
        self.itemID = itemID
        self.title = title
        self.summary = summary
        self.madeBy = madeBy
        self.workerID = workerID
        self.status = status
        self.chosenID = chosenID
        self.choices = choices.isEmpty ? CoordinatorDecisionChoice.defaultChoices : choices
        self.proofURL = proofURL
        self.createdAt = createdAt
    }

    /// True when the decision still needs the user's call.
    /// Any non-empty `chosenID` or any status other than `""`, `"pending"`, or `"open"` is resolved.
    var isPending: Bool {
        if let chosen = chosenID?.trimmingCharacters(in: .whitespacesAndNewlines), !chosen.isEmpty {
            return false
        }
        let norm = status.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return norm.isEmpty || norm == "pending" || norm == "open"
    }

    /// Top 2 concise 1-click actions for zero-scroll inline triage in the menu bar popover.
    var quickActions: [CoordinatorDecisionChoice] {
        let pool = choices.isEmpty ? CoordinatorDecisionChoice.defaultChoices : choices
        guard pool.count > 2 else { return pool }

        let primary = pool.first(where: { $0.isPrimaryAction }) ?? pool[0]
        let remaining = pool.filter { $0.id != primary.id }

        let secondaryKinds: Set<String> = ["hold", "dismiss", "reject", "decline", "deny", "cancel"]
        let secondary = remaining.first(where: { choice in
            secondaryKinds.contains(choice.kind.lowercased())
                || secondaryKinds.contains(choice.id.lowercased())
                || choice.variant?.lowercased() == "danger"
        }) ?? remaining.first(where: { $0.label.count <= 20 }) ?? remaining[0]

        return [primary, secondary]
    }

    /// Optional quiet subtitle shown only when distinct from `title`.
    var distinctSummary: String? {
        let trimmed = summary.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.caseInsensitiveCompare(title) != .orderedSame else {
            return nil
        }
        return trimmed
    }

    static func parse(_ dict: [String: Any]) -> CoordinatorDecisionItem? {
        let rawID = (dict["decision_id"] as? String)
            ?? (dict["id"] as? String)
            ?? (dict["item_id"] as? String)
            ?? ""
        let id = rawID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !id.isEmpty else { return nil }

        let rawSummary = (dict["summary"] as? String)
            ?? (dict["description"] as? String)
            ?? (dict["question"] as? String)
            ?? (dict["text"] as? String)
            ?? ""
        let summary = rawSummary.trimmingCharacters(in: .whitespacesAndNewlines)

        let rawTitle = (dict["title"] as? String)
            ?? (dict["prompt"] as? String)
            ?? ""
        let trimmedTitle = rawTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        let title = !trimmedTitle.isEmpty ? trimmedTitle : (!summary.isEmpty ? summary : "Needs your call")

        let itemID = (dict["item_id"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let madeBy = ((dict["made_by"] as? String) ?? (dict["actor"] as? String))?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let workerID = (dict["worker_id"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let status = ((dict["status"] as? String) ?? "pending").trimmingCharacters(in: .whitespacesAndNewlines)
        let chosenID = ((dict["chosen_id"] as? String) ?? (dict["selected_choice_id"] as? String))?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let createdAt = (dict["created_at"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)

        let rawChoices = (dict["choices"] as? [Any]) ?? (dict["options"] as? [Any]) ?? []
        let parsedChoices = rawChoices.compactMap(CoordinatorDecisionChoice.parse)
        let proofURL = extractProofURL(from: dict)

        return CoordinatorDecisionItem(
            id: id,
            itemID: itemID?.isEmpty == true ? nil : itemID,
            title: title,
            summary: summary,
            madeBy: madeBy?.isEmpty == true ? nil : madeBy,
            workerID: workerID?.isEmpty == true ? nil : workerID,
            status: status.isEmpty ? "pending" : status,
            chosenID: chosenID?.isEmpty == true ? nil : chosenID,
            choices: parsedChoices.isEmpty ? CoordinatorDecisionChoice.defaultChoices : parsedChoices,
            proofURL: proofURL,
            createdAt: createdAt?.isEmpty == true ? nil : createdAt
        )
    }

    private static func extractProofURL(from dict: [String: Any]) -> URL? {
        for key in ["proof_url", "url", "href"] {
            if let str = dict[key] as? String, let url = validExternalURL(str) {
                return url
            }
        }
        if let refs = dict["source_refs"] as? [Any] {
            for ref in refs {
                if let str = ref as? String, let url = validExternalURL(str) {
                    return url
                }
                if let obj = ref as? [String: Any] {
                    for key in ["url", "href", "proof_url"] {
                        if let str = obj[key] as? String, let url = validExternalURL(str) {
                            return url
                        }
                    }
                    if let path = obj["path"] as? String, !path.isEmpty {
                        let expanded = (path as NSString).expandingTildeInPath
                        if FileManager.default.fileExists(atPath: expanded) {
                            return URL(fileURLWithPath: expanded)
                        }
                    }
                }
            }
        }
        return nil
    }

    private static func validExternalURL(_ raw: String) -> URL? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmed),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else {
            return nil
        }
        return url
    }
}

/// Decodes both wrapped (`{"ok": true, "decisions": [...]}`) and unwrapped (`[...]`) `/api/decisions` payloads.
enum CoordinatorDecisionCodec {
    static func decodeAll(from data: Data) -> [CoordinatorDecisionItem] {
        guard let json = try? JSONSerialization.jsonObject(with: data, options: []) else {
            return []
        }
        let rawList = extractArray(from: json)
        return rawList.compactMap { entry in
            guard let dict = entry as? [String: Any] else { return nil }
            return CoordinatorDecisionItem.parse(dict)
        }
    }

    static func decodePending(from data: Data) -> [CoordinatorDecisionItem] {
        decodeAll(from: data).filter(\.isPending)
    }

    private static func extractArray(from json: Any) -> [Any] {
        if let array = json as? [Any] {
            return array
        }
        guard let dict = json as? [String: Any] else {
            return []
        }
        for key in ["decisions", "pending", "items", "data"] {
            if let array = dict[key] as? [Any] {
                return array
            }
            if let nested = dict[key] as? [String: Any] {
                let inner = extractArray(from: nested)
                if !inner.isEmpty { return inner }
            }
        }
        return []
    }
}

/// Resolves ONE single canonical Coordinator name, NEVER hardcoded to `"Neon"`, NEVER leaking raw socket IDs,
/// and NEVER flipping randomly between unrelated agent names.
enum CoordinatorIdentity {
    static let defaultName = "Coordinator"

    private static let socketIDPatterns: [NSRegularExpression] = {
        let patterns = [
            #"^mcp_[0-9a-f]{4,}$"#,
            #"^[a-z0-9_]+-[a-z0-9_]+-[0-9a-f]{6,}$"#,
            #"^[a-z0-9_]+:[a-z0-9_]+:[0-9a-f]{4,}$"#,
            #"^[0-9a-f]{6,}$"#,
            #"^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$"#,
        ]
        return patterns.compactMap { try? NSRegularExpression(pattern: $0, options: [.caseInsensitive]) }
    }()

    private static let genericExcluded: Set<String> = [
        "xdive", "system", "coordinator", "unknown", "local", "default", "agent", "worker",
    ]

    private static let genericHarnessNames: Set<String> = [
        "claude code", "claude", "codex", "openai", "chatgpt", "antigravity",
        "t3 code", "cursor", "windsurf", "gemini", "aider", "goose",
    ]

    /// Returns a clean human name if `raw` is not a raw socket/session ID or bare generic label.
    static func sanitizeDisplayName(_ raw: String, allowHarnessNames: Bool = false) -> String? {
        var cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return nil }

        // Reject raw socket/session identifiers before stripping anything.
        if isRawSocketIdentifier(cleaned) { return nil }

        for prefix in ["present:", "actor:", "ai:", "proc:", "live:"] {
            if cleaned.lowercased().hasPrefix(prefix) {
                cleaned = String(cleaned.dropFirst(prefix.count))
                    .trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        if let hashIdx = cleaned.firstIndex(of: "#") {
            let suffix = String(cleaned[cleaned.index(after: hashIdx)...])
                .trimmingCharacters(in: .whitespacesAndNewlines)
            cleaned = suffix.isEmpty ? String(cleaned[..<hashIdx]) : suffix
        }
        if isRawSocketIdentifier(cleaned) { return nil }

        cleaned = ActiveActors.shortName(for: cleaned).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty, !isRawSocketIdentifier(cleaned) else { return nil }

        // Reject any remaining colon/slash/underscore-heavy technical IDs.
        if cleaned.contains(":") || cleaned.contains("/") || cleaned.contains("_") {
            return nil
        }

        let lower = cleaned.lowercased()
        if genericExcluded.contains(lower) { return nil }
        if !allowHarnessNames && genericHarnessNames.contains(lower) { return nil }

        // Normalize single lowercase tokens (e.g. "neon" -> "Neon").
        if cleaned == lower, let first = cleaned.first {
            return first.uppercased() + cleaned.dropFirst()
        }
        return cleaned
    }

    static func isRawSocketIdentifier(_ raw: String) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return true }
        let range = NSRange(trimmed.startIndex..<trimmed.endIndex, in: trimmed)
        for regex in socketIDPatterns {
            if regex.firstMatch(in: trimmed, options: [], range: range) != nil {
                return true
            }
        }
        return false
    }

    /// Picks the active Coordinator actor from the live strip, preferring an on-call named coordinator.
    static func coordinatorActor(
        from actors: [ActorSeen],
        connectedNames: Set<String> = []
    ) -> ActorSeen? {
        let visible = ActiveActors.strip(from: actors, connectedNames: connectedNames).visible
        if visible.isEmpty { return nil }

        // 1. Explicit coordinator actor (by id or working_on)
        if let explicit = visible.first(where: { actor in
            let lowerID = actor.id.lowercased()
            let lowerWork = (actor.working_on ?? "").lowercased()
            return (actor.on_call == true)
                && (lowerID.contains("coordinator") || lowerWork.contains("coordinat"))
        }) {
            return explicit
        }

        // 2. First on-call actor with a human-friendly custom name
        if let onCallNamed = visible.first(where: { $0.on_call == true && sanitizeDisplayName($0.name) != nil }) {
            return onCallNamed
        }

        // 3. First visible actor with a human-friendly custom name
        if let named = visible.first(where: { sanitizeDisplayName($0.name) != nil }) {
            return named
        }

        return nil
    }

    /// Friendly display name for the Coordinator bar, Desk header, and menu-bar tooltip (never a raw socket ID).
    static func friendlyName(
        from actors: [ActorSeen],
        agentNames: [String] = [],
        seatsByAgent: [String: SeatSeen] = [:],
        canonicalDaemonName: String? = nil,
        fallback: String = defaultName
    ) -> String {
        if let daemonName = canonicalDaemonName?.trimmingCharacters(in: .whitespacesAndNewlines),
           !daemonName.isEmpty {
            if daemonName.caseInsensitiveCompare(defaultName) == .orderedSame {
                return defaultName
            }
            if let clean = sanitizeDisplayName(daemonName) {
                return clean
            }
        }

        let connected = Set(agentNames).union(seatsByAgent.keys)
        if let actor = coordinatorActor(from: actors, connectedNames: connected),
           let clean = sanitizeDisplayName(actor.name) {
            return clean
        }

        for seat in seatsByAgent.values.sorted(by: { $0.name < $1.name }) {
            if let clean = sanitizeDisplayName(seat.name) {
                return clean
            }
        }

        for name in agentNames {
            if let clean = sanitizeDisplayName(name) {
                return clean
            }
        }

        return fallback
    }

    /// External client harnesses that may appear on connected subagent/MCP actors and must NEVER
    /// hijack the local Coordinator's model provider badge (e.g. Qwen4-35B-A3B).
    private static let externalClientHarnessProviders: Set<String> = [
        "antigravity", "agy", "cursor", "cursor-agent", "windsurf",
        "zed", "t3-code", "opencode", "open-code", "pi", "pi-agent", "aider", "goose",
    ]

    /// Open-DATA ordered model/provider token rules mapping Coordinator model strings to canonical provider IDs.
    /// Specific model families (e.g. `qwen` inside `mlx-community/Qwen4-35B-A3B-4bit`) match before generic runtimes (`mlx`).
    private static let providerResolutionRules: [(tokens: [String], provider: String)] = [
        (["qwen", "qwen4", "qwen3", "qwen2", "splash"], "qwen"),
        (["claude", "anthropic", "sonnet", "opus", "haiku"], "claude"),
        (["gpt", "o1", "o3", "o4", "openai", "chatgpt", "codex"], "openai"),
        (["gemini", "google"], "gemini"),
        (["deepseek"], "deepseek"),
        (["llama", "mistral", "ollama"], "ollama"),
        (["groq"], "groq"),
        (["openrouter"], "openrouter"),
        (["mlx"], "mlx"),
    ]

    /// Matches a model or provider string against `providerResolutionRules`.
    static func inferProvider(from raw: String?) -> String? {
        guard let cleaned = raw?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !cleaned.isEmpty else {
            return nil
        }
        let tokens = Set(cleaned.components(separatedBy: CharacterSet.alphanumerics.inverted).filter { !$0.isEmpty })
        for rule in providerResolutionRules {
            if rule.tokens.contains(where: { tok in
                tokens.contains(tok) || (tok.count >= 4 && cleaned.contains(tok))
            }) {
                return rule.provider
            }
        }
        return nil
    }

    /// Canonical Coordinator provider resolver used across Popover, Coordinator Desk, and Settings.
    /// Priority:
    /// 1. `daemonCoordinatorModel` mapped via open-DATA rules (e.g. `mlx-community/Qwen4-35B-A3B-4bit` -> `"qwen"`).
    /// 2. `daemonCoordinatorProvider` when it is NOT an external client harness hijack (never `"antigravity"`).
    /// 3. Optional `fallbackModel` / `fallbackProvider` (filtered against harness hijacks).
    /// Never reads `coordinatorActor?.provider`, so a connected Antigravity subagent can never override Qwen.
    static func resolveProvider(
        model: String?,
        daemonProvider: String?,
        fallbackModel: String? = nil,
        fallbackProvider: String? = nil
    ) -> String? {
        if let fromModel = inferProvider(from: model) {
            return fromModel
        }
        if let rawDaemon = daemonProvider?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
           !rawDaemon.isEmpty,
           !externalClientHarnessProviders.contains(rawDaemon) {
            return inferProvider(from: rawDaemon) ?? rawDaemon
        }
        if let fromFallbackModel = inferProvider(from: fallbackModel) {
            return fromFallbackModel
        }
        if let rawFallback = fallbackProvider?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
           !rawFallback.isEmpty,
           !externalClientHarnessProviders.contains(rawFallback) {
            return inferProvider(from: rawFallback) ?? rawFallback
        }
        return nil
    }
}

// MARK: - AppState Coordinator Decisions Polling & 1-Click Response

extension AppState {
    /// Single canonical live Coordinator name synced with `xdive-daemon` (never hardcoded `"Neon"`, never flips).
    var coordinatorDisplayName: String {
        CoordinatorIdentity.friendlyName(
            from: actors,
            agentNames: agentNames,
            seatsByAgent: seatsByAgent,
            canonicalDaemonName: daemonCoordinatorName
        )
    }

    /// Single canonical Coordinator provider icon key (`"qwen"`, `"claude"`, `"openai"`, `"gemini"`, etc.)
    /// resolved from `daemonCoordinatorModel` -> `daemonCoordinatorProvider`, NEVER hijacked by a connected
    /// Antigravity subagent or client actor.
    var resolvedCoordinatorProvider: String? {
        CoordinatorIdentity.resolveProvider(
            model: daemonCoordinatorModel,
            daemonProvider: daemonCoordinatorProvider,
            fallbackModel: model,
            fallbackProvider: provider
        )
    }

    /// Live Coordinator actor if present in the active strip.
    var coordinatorActor: ActorSeen? {
        CoordinatorIdentity.coordinatorActor(from: actors, connectedNames: connectedActorNames)
    }

    /// Base HTTP URL for daemon `/api/decisions` calls.
    var coordinatorDecisionsBaseURL: URL {
        if let override = decisionsBaseURLOverride {
            return override
        }
        if let port = brain.listeningPort {
            return URL(string: "http://127.0.0.1:\(port)/") ?? ScreenLayerHostController.daemonURL()
        }
        return ScreenLayerHostController.daemonURL()
    }

    /// Auto-activates lightweight Coordinator decision polling (immediate read + every 5s, zero churn).
    @MainActor
    func startCoordinatorDecisionPolling() {
        guard coordinatorDecisionPollTask == nil else { return }
        coordinatorDecisionPollTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                guard let self else { break }
                await self.refreshPendingDecisions()
                let delaySeconds = max(0.5, self.decisionPollIntervalSeconds)
                try? await Task.sleep(for: .milliseconds(Int(delaySeconds * 1000)))
            }
        }
    }

    @MainActor
    func stopCoordinatorDecisionPolling() {
        coordinatorDecisionPollTask?.cancel()
        coordinatorDecisionPollTask = nil
    }

    /// Cheap read of `GET <baseURL>/api/decisions` + canonical Coordinator identity (`GET /api/coordinator`),
    /// updating published state only on actual diff.
    @MainActor
    func refreshPendingDecisions() async {
        let url = Self.decisionsEndpointURL(base: coordinatorDecisionsBaseURL, path: "api/decisions")
        var req = URLRequest(url: url)
        req.httpMethod = "GET"
        req.timeoutInterval = 1.5
        req.setValue("application/json", forHTTPHeaderField: "Accept")

        do {
            let (data, response) = try await performDecisionsRequest(req)
            if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
                return
            }
            let decoded = CoordinatorDecisionCodec.decodePending(from: data)
                .filter { !respondingDecisionIDs.contains($0.id) }
            let previousIDs = Set(pendingDecisions.map(\.id))
            let newlyArrived = decoded.filter { !previousIDs.contains($0.id) }
            if pendingDecisions != decoded {
                pendingDecisions = decoded
            }
            if hasCompletedInitialDecisionPoll && !newlyArrived.isEmpty {
                triggerSoundCue(.decisionNeedsYou)
            }
            hasCompletedInitialDecisionPoll = true
        } catch {
            // Daemon may still be starting; stay calm and keep current state with zero noise.
        }

        // Only poll /api/coordinator when using the live transport (keeps unit tests with single-endpoint mocks untouched).
        guard decisionsTransport == nil else { return }
        let coordURL = Self.decisionsEndpointURL(base: coordinatorDecisionsBaseURL, path: "api/coordinator")
        var coordReq = URLRequest(url: coordURL)
        coordReq.httpMethod = "GET"
        coordReq.timeoutInterval = 1.0
        coordReq.setValue("application/json", forHTTPHeaderField: "Accept")
        if let (cdata, cresp) = try? await performDecisionsRequest(coordReq),
           let http = cresp as? HTTPURLResponse, (200..<300).contains(http.statusCode),
           let obj = (try? JSONSerialization.jsonObject(with: cdata)) as? [String: Any] {
            let nextName = (obj["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let nextProvider = (obj["provider"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let nextModel = (obj["model"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            if let nextName, !nextName.isEmpty, daemonCoordinatorName != nextName {
                daemonCoordinatorName = nextName
            }
            if daemonCoordinatorProvider != nextProvider {
                daemonCoordinatorProvider = nextProvider
            }
            if daemonCoordinatorModel != nextModel {
                daemonCoordinatorModel = nextModel
            }
        }
    }

    /// L083 1-click decision response directly from Swift:
    /// optimistically removes the decision from `pendingDecisions` and POSTs to
    /// `POST /api/decisions/<id>/respond` (with automatic fallback to `POST /api/decisions/respond`
    /// when talking to a daemon build that only mounts the flat route).
    @MainActor
    @discardableResult
    func respondToDecision(id: String, choice: String, modality: String = "click") async -> Bool {
        let decisionID = id.trimmingCharacters(in: .whitespacesAndNewlines)
        let choiceID = choice.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !decisionID.isEmpty, !choiceID.isEmpty else { return false }

        let previous = pendingDecisions
        let targetDecision = previous.first(where: { $0.id == decisionID })

        respondingDecisionIDs.insert(decisionID)
        defer { respondingDecisionIDs.remove(decisionID) }

        // Optimistic update so the popover responds instantaneously on click.
        if pendingDecisions.contains(where: { $0.id == decisionID }) {
            pendingDecisions.removeAll(where: { $0.id == decisionID })
        }

        // If this choice is a jump-to-worker action, open the worker surface right away.
        if choiceID.lowercased() == "jump_to_worker",
           let workerID = targetDecision?.workerID, !workerID.isEmpty {
            let matched = actors.first(where: {
                $0.id.caseInsensitiveCompare(workerID) == .orderedSame
                    || $0.name.caseInsensitiveCompare(workerID) == .orderedSame
            })
            onOpenSurfaceViewer?(matched.map { [$0] } ?? actors)
        }

        let payload: [String: Any] = [
            "decision_id": decisionID,
            "choice_id": choiceID,
            "choice": choiceID,
            "modality": modality,
            "actor": "actor:local",
        ]
        guard let body = try? JSONSerialization.data(withJSONObject: payload, options: []) else {
            pendingDecisions = previous
            return false
        }

        let encodedID = decisionID.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? decisionID
        let primaryURL = Self.decisionsEndpointURL(
            base: coordinatorDecisionsBaseURL,
            path: "api/decisions/\(encodedID)/respond"
        )

        do {
            let statusCode = try await postDecisionResponse(to: primaryURL, body: body)
            if (200..<300).contains(statusCode) {
                return true
            }
            // Fall back cleanly to flat POST /api/decisions/respond if the server doesn't expose /{id}/respond.
            if statusCode == 404 || statusCode == 405 {
                let fallbackURL = Self.decisionsEndpointURL(
                    base: coordinatorDecisionsBaseURL,
                    path: "api/decisions/respond"
                )
                let fallbackCode = try await postDecisionResponse(to: fallbackURL, body: body)
                if (200..<300).contains(fallbackCode) || fallbackCode == 404 {
                    return (200..<300).contains(fallbackCode)
                }
            }
            pendingDecisions = previous
            return false
        } catch {
            pendingDecisions = previous
            return false
        }
    }

    private func postDecisionResponse(to url: URL, body: Data) async throws -> Int {
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = 2.0
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        req.httpBody = body
        let (_, response) = try await performDecisionsRequest(req)
        return (response as? HTTPURLResponse)?.statusCode ?? 200
    }

    private func performDecisionsRequest(_ request: URLRequest) async throws -> (Data, URLResponse) {
        if let transport = decisionsTransport {
            return try await transport(request)
        }
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = request.timeoutInterval
        cfg.timeoutIntervalForResource = max(request.timeoutInterval, 2.5)
        cfg.connectionProxyDictionary = [:]
        let session = URLSession(configuration: cfg)
        defer { session.finishTasksAndInvalidate() }
        return try await session.data(for: request)
    }

    static func decisionsEndpointURL(base: URL, path: String) -> URL {
        guard var comps = URLComponents(url: base, resolvingAgainstBaseURL: false) else {
            return base.appendingPathComponent(path)
        }
        let normalizedPath = path.hasPrefix("/") ? path : "/\(path)"
        comps.path = normalizedPath
        comps.query = nil
        comps.fragment = nil
        return comps.url ?? base.appendingPathComponent(path)
    }
}
