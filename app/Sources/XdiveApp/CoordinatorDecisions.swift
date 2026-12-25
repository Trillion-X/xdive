import AppKit
import Foundation
import XdiveClient
import XdiveCore

/// One actionable button/option on a pending peer decision card (`xdive_decide`).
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

/// Live pending decision surfaced by any peer in the room (`GET /api/decisions`).
struct CoordinatorDecisionItem: Identifiable, Equatable, Sendable {
    var id: String
    var itemID: String?
    var title: String
    var summary: String
    var madeBy: String?
    var actorName: String?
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
        actorName: String? = nil,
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
        self.actorName = actorName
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

    /// Resolves the peer attribution label for inline cards (never `"Coordinator"`).
    func peerName(matching actors: [ActorSeen]) -> String {
        if let explicit = actorName?.trimmingCharacters(in: .whitespacesAndNewlines),
           !explicit.isEmpty,
           explicit.caseInsensitiveCompare("coordinator") != .orderedSame {
            return ActiveActors.shortName(for: explicit)
        }
        let keys = [madeBy, workerID].compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        for key in keys {
            if let matched = actors.first(where: {
                $0.id.caseInsensitiveCompare(key) == .orderedSame
                    || $0.name.caseInsensitiveCompare(key) == .orderedSame
            }) {
                return ActiveActors.shortName(for: matched.name)
            }
        }
        if let first = keys.first,
           first.caseInsensitiveCompare("coordinator") != .orderedSame,
           !first.lowercased().hasPrefix("coordinator:"),
           !first.contains(":") {
            return ActiveActors.shortName(for: first)
        }
        return "A peer"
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
        let madeBy = ((dict["made_by"] as? String) ?? (dict["actor_id"] as? String) ?? (dict["actor"] as? String))?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let actorName = (dict["actor_name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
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
            actorName: actorName?.isEmpty == true ? nil : actorName,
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

// MARK: - AppState Peer Decisions Polling & 1-Click Response

extension AppState {
    /// Base HTTP URL for daemon `/api/decisions` and `/api/voice/settings` calls.
    var coordinatorDecisionsBaseURL: URL {
        if let override = decisionsBaseURLOverride {
            return override
        }
        if let port = brain.listeningPort {
            return URL(string: "http://127.0.0.1:\(port)/") ?? ScreenLayerHostController.daemonURL()
        }
        return ScreenLayerHostController.daemonURL()
    }

    /// Auto-activates lightweight peer decision polling (immediate read + every 5s, zero churn).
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

    /// Cheap read of `GET <baseURL>/api/decisions`, updating published state only on actual diff.
    /// Zero `/api/coordinator` polling.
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
            // A knock has its own chime.
            let newlyArrived = decoded.filter { !previousIDs.contains($0.id) && !$0.id.hasPrefix("knock:") }
            if pendingDecisions != decoded {
                pendingDecisions = decoded
            }
            NoticeFeed.shared.decisionsPending(decoded)
            if hasCompletedInitialDecisionPoll && !newlyArrived.isEmpty {
                triggerSoundCue(.decisionNeedsYou)
            }
            hasCompletedInitialDecisionPoll = true
        } catch {
            // Daemon may still be starting; stay calm and keep current state with zero noise.
        }
    }

    /// 1-click decision response directly from Swift:
    /// optimistically removes the decision from `pendingDecisions` and POSTs to
    /// `POST /api/decisions/<id>/respond` (with fallback to `POST /api/decisions/respond`).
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

        if pendingDecisions.contains(where: { $0.id == decisionID }) {
            pendingDecisions.removeAll(where: { $0.id == decisionID })
        }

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

    /// Thin room-scoped chat aliases so the equal-peer popover avoids legacy naming.
    func setRoomChatExpanded(_ expanded: Bool) {
        setCoordinatorChatExpanded(expanded)
    }

    @discardableResult
    func recordRoomMessage(
        id: String?,
        role: String,
        text: String,
        partial: Bool,
        modality: String,
        timestamp: Date = Date(),
        speakerId: String? = nil,
        speakerName: String? = nil,
        speakerVerified: Bool = false,
        persistedEventID: String? = nil,
        turnID: String? = nil,
        isHydrationReplay: Bool = false,
        excludingIndices: Set<Int> = []
    ) -> Int? {
        recordCoordinatorMessage(
            id: id,
            role: role,
            text: text,
            partial: partial,
            modality: modality,
            timestamp: timestamp,
            speakerId: speakerId,
            speakerName: speakerName,
            speakerVerified: speakerVerified,
            persistedEventID: persistedEventID,
            turnID: turnID,
            isHydrationReplay: isHydrationReplay,
            excludingIndices: excludingIndices
        )
    }
}

typealias PeerDecisionItem = CoordinatorDecisionItem
typealias RoomMarkdownToken = CoordinatorMarkdownToken
typealias RoomMarkdownText = CoordinatorMarkdownText

// MARK: - Safe Inline Markdown Rendering for Room Chat Bubbles

struct CoordinatorMarkdownToken: Equatable, Sendable {
    let text: String
    let isBold: Bool
    let isItalic: Bool
    let isCode: Bool
}

enum CoordinatorMarkdownText {
    /// Parses inline Markdown (`**bold**`, `*italic*`, `` `code` ``, `[link](url)`) while
    /// preserving whitespace and newlines, safely falling back to plain text on malformed input
    /// so raw `**` asterisks never clutter chat bubbles.
    static func attributed(from raw: String) -> AttributedString {
        guard !raw.isEmpty else { return AttributedString() }
        let normalized = stripDanglingEmphasisMarkers(raw)
        if let parsed = try? AttributedString(
            markdown: normalized,
            options: .init(
                interpretedSyntax: .inlineOnlyPreservingWhitespace,
                failurePolicy: .returnPartiallyParsedIfPossible
            )
        ) {
            return parsed
        }
        return AttributedString(normalized.replacingOccurrences(of: "**", with: ""))
    }

    /// Splits Markdown text into styled word tokens for fluid blur-in streaming while keeping
    /// inline bold/italic/code formatting active and stripping raw `**` delimiters mid-stream.
    static func streamingTokens(from raw: String) -> [CoordinatorMarkdownToken] {
        guard !raw.isEmpty else { return [] }
        let parsed = attributed(from: raw)
        var result: [CoordinatorMarkdownToken] = []
        for run in parsed.runs {
            let chunk = String(parsed[run.range].characters)
            let intent = run.inlinePresentationIntent ?? []
            let isBold = intent.contains(.stronglyEmphasized)
            let isItalic = intent.contains(.emphasized)
            let isCode = intent.contains(.code)
            for word in chunk.split(whereSeparator: { $0.isWhitespace }) {
                let cleaned = String(word)
                guard !cleaned.isEmpty else { continue }
                result.append(CoordinatorMarkdownToken(
                    text: cleaned,
                    isBold: isBold,
                    isItalic: isItalic,
                    isCode: isCode
                ))
            }
        }
        return result
    }

    /// Removes unmatched trailing `**` markers during partial streaming so raw asterisks
    /// never flash on screen before the closing delimiter arrives.
    static func stripDanglingEmphasisMarkers(_ raw: String) -> String {
        let count = raw.components(separatedBy: "**").count - 1
        guard count > 0, count % 2 != 0 else { return raw }
        if let lastRange = raw.range(of: "**", options: .backwards) {
            var copy = raw
            copy.removeSubrange(lastRange)
            return copy
        }
        return raw
    }
}
