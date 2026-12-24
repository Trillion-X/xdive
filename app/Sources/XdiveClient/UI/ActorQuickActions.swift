import AppKit
import Combine
import ScreenLookMacChrome
import SwiftUI
import TrillionScreens
import XdiveCore

public struct LinkButton: ButtonStyle {
    public var color: Color

    public init(color: Color = Theme.Palette.ink2) {
        self.color = color
    }

    public func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(Theme.Typography.callout)
            .foregroundStyle(color)
            .opacity(configuration.isPressed ? 0.6 : 1)
    }
}

public extension View {
    func glassControlFace(
        elevated: Bool = false,
        hovered: Bool = false,
        cornerRadius: CGFloat = Theme.Radius.button
    ) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        return self
            .background(GlassSurfaceBackground(elevated: elevated, hovered: hovered, cornerRadius: cornerRadius))
            .contentShape(shape)
    }

    func buttonFace(
        primary: Bool,
        pressed: Bool,
        cornerRadius: CGFloat = Theme.Radius.button
    ) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        return self
            .background(TactileButtonFace(primary: primary, pressed: pressed, cornerRadius: cornerRadius))
            .contentShape(shape)
    }
}

// MARK: - Active Actors Filtering & Ranking (Single Source of Truth)

/// Filters and ranks the actor list so both the menu-bar popover and floating on-screen
/// actor cursors show ALL live active agents (never dead historical session transcripts).
public enum ActiveActors {
    /// Default strip limit (unlimited — `TeammatesScrollStripView` is horizontally scrollable).
    public static let maxVisible = Int.max

    public struct Strip: Equatable {
        public let visible: [ActorSeen]
        public let overflowCount: Int
        public let idleZombies: [ActorSeen]
        public let dormantDrawer: [ActorSeen]

        public init(
            visible: [ActorSeen],
            overflowCount: Int,
            idleZombies: [ActorSeen] = [],
            dormantDrawer: [ActorSeen] = []
        ) {
            self.visible = visible
            self.overflowCount = overflowCount
            self.idleZombies = idleZombies
            self.dormantDrawer = dormantDrawer
        }
    }

    private static func normalizedLifecycle(_ actor: ActorSeen) -> String? {
        guard let raw = actor.lifecycle?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !raw.isEmpty else { return nil }
        return raw
    }

    /// True when an actor is in the recent-dormant tier (`lifecycle == "dormant"`),
    /// folded cleanly into `Strip.dormantDrawer` instead of cluttering the live room or vanishing.
    public static func isDormant(_ actor: ActorSeen, connectedNames: Set<String> = []) -> Bool {
        if actor.speaking { return false }
        return normalizedLifecycle(actor) == "dormant"
    }

    /// True when an actor is archived (`lifecycle == "archived"`).
    public static func isArchived(_ actor: ActorSeen) -> Bool {
        if actor.speaking { return false }
        return normalizedLifecycle(actor) == "archived"
    }

    /// True when an actor is marked as an idle background zombie terminal/process
    /// and is neither speaking, actively connected, nor explicitly classified `active` / `idle_ready` / `dormant`.
    public static func isIdleZombie(_ actor: ActorSeen, connectedNames: Set<String> = []) -> Bool {
        if actor.speaking { return false }
        if let lifecycle = normalizedLifecycle(actor),
           lifecycle == "active" || lifecycle == "idle_ready" || lifecycle == "dormant" {
            return false
        }
        if isOnCall(actor, connectedNames: connectedNames) { return false }
        return actor.is_idle_zombie == true
    }

    /// True when an agent is actively connected to the live xdive call (`present` / MCP / socket)
    /// rather than merely discovered passively on disk.
    public static func isOnCall(_ actor: ActorSeen, connectedNames: Set<String> = []) -> Bool {
        if let explicit = actor.on_call {
            return explicit || actor.speaking
        }
        if actor.speaking || actor.id.hasPrefix("present:") {
            return true
        }
        return connectedNames.contains(actor.name)
    }

    /// True when a row looks like a cold historical transcript dump scraped from disk
    /// (not speaking, not on the call, no voice seat, not currently connected to the brain).
    public static func isHistoricalTranscript(_ actor: ActorSeen, connectedNames: Set<String>) -> Bool {
        if actor.speaking { return false }
        if let lifecycle = normalizedLifecycle(actor),
           lifecycle == "active" || lifecycle == "idle_ready" || lifecycle == "dormant" {
            return false
        }
        if actor.on_call == true { return false }
        if let voice = actor.voice, !voice.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return false }
        if connectedNames.contains(actor.name) { return false }
        if actor.id.hasPrefix("actor:") { return true }
        return hasGenericSessionPattern(actor.name)
    }

    /// Generic "<Harness> in <folder>" naming used for unnamed disk session files.
    private static func hasGenericSessionPattern(_ name: String) -> Bool {
        guard let range = name.range(of: " in ") else { return false }
        let prefix = name[..<range.lowerBound].trimmingCharacters(in: .whitespacesAndNewlines)
        let suffix = name[range.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines)
        return !prefix.isEmpty && !suffix.isEmpty
    }

    /// True when `value` looks like a raw internal Rust MCP transport ID (e.g. `mcp_rust_1a297...`,
    /// `actor:mcp_rust_1a297...`, or `layer:mcp_rust_1a297...`) that should never appear as a
    /// user-facing label.
    public static func isInternalTransportID(_ value: String) -> Bool {
        var trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !trimmed.isEmpty else { return false }
        for prefix in ["layer:", "actor:", "client:"] {
            if trimmed.hasPrefix(prefix) {
                trimmed = String(trimmed.dropFirst(prefix.count))
                    .trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        if trimmed.hasPrefix("mcp_rust_") || trimmed.hasPrefix("mcp-rust-") || trimmed == "mcp_rust" {
            return true
        }
        return false
    }

    /// True when an actor carries only a raw internal `mcp_rust_*` transport ID with no real
    /// human/agent name or provider identity and is not actively speaking.
    public static func isUnnamedInternalTransportActor(_ actor: ActorSeen, connectedNames: Set<String> = []) -> Bool {
        if actor.speaking { return false }
        let trimmedName = actor.name.trimmingCharacters(in: .whitespacesAndNewlines)
        if isInternalTransportID(trimmedName) {
            return true
        }
        if isInternalTransportID(actor.id) && (trimmedName.isEmpty || isInternalTransportID(trimmedName)) {
            return true
        }
        return false
    }

    /// Returns a clean human-readable display name for a layer title or actor label, replacing
    /// any raw internal `mcp_rust_*` identifier with `"Agent"` (or `"Agent's layer"`).
    public static func sanitizeLayerTitle(_ title: String, fallbackActorName: String) -> String {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "\(fallbackActorName)'s layer" }
        let lower = trimmed.lowercased()
        if isInternalTransportID(trimmed) {
            return "\(fallbackActorName)'s layer"
        }
        if lower.hasPrefix("mcp_rust_") || lower.hasPrefix("mcp-rust-") || lower.contains("mcp_rust_") || lower.contains("mcp-rust-") {
            return "\(fallbackActorName)'s layer"
        }
        return trimmed
    }

    /// Compact chip label: preserves named seats ("Ada"), condenses generic
    /// "<Harness> in <project>" names to "<project>", trims session suffixes
    /// like "Claude Code · ai-command-center" or "Antigravity · 7540c7ed" to the
    /// concise actor name ("Claude Code", "Antigravity"), and hides raw internal
    /// `mcp_rust_*` transport IDs.
    public static func shortName(for name: String) -> String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if isInternalTransportID(trimmed) {
            return "Agent"
        }
        // Only "<Harness> in <folder>" is condensed to the folder; a real title keeps its words.
        if let range = trimmed.range(of: " in "), isBareProviderName(String(trimmed[..<range.lowerBound])) {
            let folder = trimmed[range.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines)
            if !folder.isEmpty && !isInternalTransportID(folder) { return folder }
        }
        if let range = trimmed.range(of: " · ") {
            let prefix = trimmed[..<range.lowerBound].trimmingCharacters(in: .whitespacesAndNewlines)
            if !prefix.isEmpty && !isInternalTransportID(prefix) { return prefix }
        }
        if trimmed.lowercased().contains("mcp_rust_") || trimmed.lowercased().contains("mcp-rust-") {
            return "Agent"
        }
        return trimmed
    }

    /// What friends may call an AI: the name somebody gave it, else its program's. Never a chat's title, a folder or a subject,
    /// which tell what its owner works on: a name is one or two words, and ends where it goes on to say what it is about.
    public static func nameForFriends(_ actor: ActorSeen) -> String {
        let goesOn = #/\s+(in|on|at|for|with|and)\s+|\s+[^\w\s]+\s+|[:;,(\[|/\\]/#.ignoresCase()
        let name = actor.name.split(separator: goesOn, maxSplits: 1).first.map { $0.trimmingCharacters(in: .whitespaces) } ?? ""
        let isGiven = !actor.id.hasPrefix("session:") && actor.name != actor.sessionTitle && !isInternalTransportID(name)
            && (1 ... 2).contains(name.split { $0.isWhitespace || "-_".contains($0) }.count) && name.count <= 24
        let program = provider(for: actor).flatMap(ProviderBrand.resolve)
        return isGiven ? name : program == nil || program == .custom ? "AI" : program!.displayName
    }

    /// Lowercased bare provider / harness names that duplicate the overlapping provider logo
    /// and are omitted from compact chips until the actor has a real/custom name.
    private static let bareProviderLabels: Set<String> = [
        "claude", "claude code", "claude-code", "anthropic",
        "antigravity", "agy",
        "codex", "openai", "chatgpt", "chatgpt plan", "gpt",
        "gemini", "google", "google gemini", "google-gemini",
        "t3", "t3 code", "t3-code", "t3code",
        "opencode", "open-code",
        "hermes",
        "cursor", "cursor-agent",
        "windsurf", "codeium",
        "pi", "pi-agent",
        "aider",
        "goose",
        "zed", "zed-acp", "zed (acp)",
        "ollama",
        "mlx", "mlx-local", "mlx local", "apple-mlx",
        "openrouter", "open-router",
        "deepseek",
        "groq",
        "local", "lm studio", "lm-studio", "lmstudio", "on-device",
    ]

    /// True when `name` is just a bare provider/harness identifier with no custom actor name.
    public static func isBareProviderName(_ name: String) -> Bool {
        let cleaned = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return !cleaned.isEmpty && bareProviderLabels.contains(cleaned)
    }

    /// Optional text label shown beside `[Avatar]⫘[Logo]` inside an `ActorChip`.
    public static func chipLabel(for actor: ActorSeen) -> String? {
        if isInternalTransportID(actor.name) {
            return nil
        }
        let short = shortName(for: actor.name)
        guard !short.isEmpty, !isInternalTransportID(short) else { return nil }

        guard let slug = provider(for: actor),
              let brand = ProviderBrand.resolve(slug),
              brand != .custom,
              brand.assetName != nil else {
            return short
        }

        if isBareProviderName(short) {
            return nil
        }

        let trimmed = actor.name.trimmingCharacters(in: .whitespacesAndNewlines)
        if let range = trimmed.range(of: " in ") {
            let prefix = String(trimmed[..<range.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
            if isBareProviderName(prefix) {
                return nil
            }
        }

        return short
    }

    /// Resolves the avatar status ring state for an actor.
    public static func status(for actor: ActorSeen, needsAttention: Bool = false) -> ActorAvatarStatus {
        if actor.speaking { return .speaking }
        if needsAttention { return .needsYou }
        if let explicitOnCall = actor.on_call {
            return explicitOnCall ? .working : .idle
        }
        if let work = actor.working_on, !work.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return .working
        }
        return .idle
    }

    /// Unmistakable call status copy for the selected agent detail strip.
    public static func callStatusLabel(for actor: ActorSeen, connectedNames: Set<String> = []) -> String {
        isOnCall(actor, connectedNames: connectedNames) ? "On the call" : "Not on call yet"
    }

    /// Resolves the provider/harness slug for an actor (explicit `actor.provider`,
    /// else inferred from `actor.id` or `actor.name`).
    public static func provider(for actor: ActorSeen, fallback: String? = nil) -> String? {
        if let brand = ProviderBrand.infer(actorId: actor.id, actorName: actor.name, explicitProvider: actor.provider) {
            return brand.rawValue
        }
        if let fallback, let brand = ProviderBrand.resolve(fallback) {
            return brand.rawValue
        }
        return nil
    }

    /// Resolves distinct `(harness, model)` brand slugs for the 3-icon identity stack
    /// `[Avatar] ⫘ [Harness] ⫘ [Model]` using explicit actor metadata first and safe
    /// non-fabricated token inference only when distinct.
    public static func harnessAndModel(for actor: ActorSeen) -> (harness: String?, model: String?) {
        let explicitHarness = actor.harnessId?.trimmingCharacters(in: .whitespacesAndNewlines)
        let isNativeXdivePeer: Bool = {
            if actor.id.lowercased().hasPrefix("peer:") || actor.id.lowercased().hasPrefix("stream:") {
                return true
            }
            if actor.harnessKind?.lowercased() == "stream" && (explicitHarness == nil || explicitHarness?.isEmpty == true) {
                return true
            }
            return false
        }()

        let harnessSlug: String? = {
            if let raw = explicitHarness, !raw.isEmpty,
               let brand = ProviderBrand.resolve(raw),
               brand != .custom,
               brand.assetName != nil {
                return brand.rawValue
            }
            if isNativeXdivePeer {
                return "xdive"
            }
            if let raw = explicitHarness, !raw.isEmpty,
               let brand = ProviderBrand.resolve(raw),
               brand != .custom {
                return brand.rawValue
            }
            if let rawProv = actor.provider?.trimmingCharacters(in: .whitespacesAndNewlines), !rawProv.isEmpty,
               let brand = ProviderBrand.resolve(rawProv), brand != .custom {
                return brand.rawValue
            }
            return provider(for: actor)
        }()

        let explicitModel = actor.model?.trimmingCharacters(in: .whitespacesAndNewlines)
        let modelFromExplicit: String? = {
            guard let explicitModel, !explicitModel.isEmpty else { return nil }
            if let brand = ProviderBrand.resolve(explicitModel),
               brand.hasLogo {
                return brand.rawValue
            }
            if explicitModel.lowercased().contains("local") {
                return "local"
            }
            return explicitModel
        }()

        let modelFromProviderOrTitle: String? = {
            if let explicitProv = actor.provider?.trimmingCharacters(in: .whitespacesAndNewlines),
               !explicitProv.isEmpty {
                if let brand = ProviderBrand.resolve(explicitProv),
                   brand != .custom,
                   brand.rawValue != harnessSlug {
                    return brand.rawValue
                }
            }
            // Check sessionTitle / name for explicit model family tokens when daemon left `model == nil`
            let combined = [actor.sessionTitle, actor.name]
                .compactMap { $0?.lowercased() }
                .joined(separator: " ")
            if !combined.isEmpty {
                if combined.contains("gemini") || combined.contains("gemma") || combined.contains("neon") || combined.contains("helium") || combined.contains("carbon") {
                    if harnessSlug != "gemini" { return "gemini" }
                } else if combined.contains("claude") || combined.contains("sonnet") || combined.contains("opus") || combined.contains("haiku") {
                    if harnessSlug != "anthropic" { return "anthropic" }
                } else if combined.contains("gpt") || combined.contains("codex") || combined.contains("openai") {
                    if harnessSlug != "openai" { return "openai" }
                } else if combined.contains("qwen") {
                    if harnessSlug != "qwen" { return "qwen" }
                } else if combined.contains("deepseek") {
                    if harnessSlug != "deepseek" { return "deepseek" }
                } else if isNativeXdivePeer && combined.contains("local") {
                    if harnessSlug != "local" { return "local" }
                }
            }
            return nil
        }()

        let resolvedModel = modelFromExplicit ?? modelFromProviderOrTitle
        // An app keeps its own name, so it gets its own icon: "claude-desktop" is more than "anthropic".
        let app = explicitHarness.flatMap { AppIcons.shared.isApp($0) ? $0 : nil } ?? harnessSlug
        if let resolvedModel, resolvedModel == harnessSlug {
            return (app, nil)
        }
        return (app, resolvedModel)
    }

    /// The room as people see it. A session nobody named goes by its session title instead of being
    /// dropped as an unnamed connection, and one chat connected twice is one peer (its newest connection).
    public static func presentable(
        _ actors: [ActorSeen],
        metadata: [String: HarnessSessionMetadata]
    ) -> [ActorSeen] {
        let unnamed = actors.map { actor -> ActorSeen in
            guard isInternalTransportID(actor.id), actor.name == actor.sessionTitle else { return actor }
            var next = actor
            next.name = actor.id
            return next
        }
        let titled = HarnessSessionMetadataResolver.enrich(unnamed, using: metadata).map { actor -> ActorSeen in
            guard isInternalTransportID(actor.name),
                  let title = actor.sessionTitle, !title.isEmpty, !isInternalTransportID(title) else { return actor }
            var next = actor
            next.name = title
            return next
        }
        var newest: [String: Int] = [:]
        for (index, actor) in titled.enumerated() {
            if let session = actor.sessionId, isInternalTransportID(actor.id) { newest[session] = index }
        }
        return titled.enumerated().filter { index, actor in
            guard let session = actor.sessionId, isInternalTransportID(actor.id) else { return true }
            return newest[session] == index
        }.map(\.element)
    }

    /// The two rows of a room tile: the name beside the icons, and the session title under them.
    /// A session that goes by its title shows it once, in the title row.
    public static func tileRows(for actor: ActorSeen) -> (label: String?, title: String?) {
        if let title = cleanedSessionTitle(for: actor) { return (chipLabel(for: actor), title) }
        if let title = actor.sessionTitle, !title.isEmpty, title == actor.name { return (nil, title) }
        return (chipLabel(for: actor), nil)
    }

    /// Clean, human-readable session thread title (never raw UUIDs, empty strings, or duplicate display names).
    public static func cleanedSessionTitle(for actor: ActorSeen) -> String? {
        guard let raw = actor.sessionTitle?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty else {
            return nil
        }
        if isInternalTransportID(raw) { return nil }
        let short = shortName(for: actor.name).trimmingCharacters(in: .whitespacesAndNewlines)
        if raw.caseInsensitiveCompare(short) == .orderedSame
            || raw.caseInsensitiveCompare(actor.name.trimmingCharacters(in: .whitespacesAndNewlines)) == .orderedSame {
            return nil
        }
        return raw
    }

    /// Returns live active & `idle_ready` actors: speaking first, then active/on-call agents,
    /// then `idle_ready` / active disk work, deduplicated ONLY by `actor.id` (never by bare provider name)
    /// so every spawned subagent and distinct live session stays visible. Peers with `lifecycle == "dormant"`
    /// are folded into `Strip.dormantDrawer` instead of disappearing or cluttering the live room.
    public static func strip(
        from actors: [ActorSeen],
        connectedNames: Set<String> = [],
        limit: Int? = nil,
        includeIdleZombies: Bool = false
    ) -> Strip {
        let nonHistorical = actors.filter {
            !isArchived($0)
                && !isHistoricalTranscript($0, connectedNames: connectedNames)
                && !isUnnamedInternalTransportActor($0, connectedNames: connectedNames)
        }
        var dormantSeen = Set<String>()
        var dormant: [ActorSeen] = []
        var nonDormant: [ActorSeen] = []
        for actor in nonHistorical {
            if isDormant(actor, connectedNames: connectedNames) {
                if dormantSeen.insert(actor.id).inserted {
                    dormant.append(actor)
                }
            } else {
                nonDormant.append(actor)
            }
        }

        let zombies = nonDormant.filter { isIdleZombie($0, connectedNames: connectedNames) }
        let live = includeIdleZombies
            ? nonDormant
            : nonDormant.filter { !isIdleZombie($0, connectedNames: connectedNames) }
        guard !live.isEmpty else {
            return Strip(visible: [], overflowCount: 0, idleZombies: zombies, dormantDrawer: dormant)
        }
        if let limit, limit <= 0 {
            return Strip(visible: [], overflowCount: 0, idleZombies: zombies, dormantDrawer: dormant)
        }

        let ranked = live.enumerated().sorted { lhs, rhs in
            let lp = priority(lhs.element, connectedNames: connectedNames)
            let rp = priority(rhs.element, connectedNames: connectedNames)
            return lp != rp ? lp < rp : lhs.offset < rhs.offset
        }.map(\.element)

        var seenIDs = Set<String>()
        var unique: [ActorSeen] = []
        for actor in ranked {
            guard seenIDs.insert(actor.id).inserted else { continue }
            unique.append(actor)
        }
        let filteredDormant = Array(dormant.filter { !seenIDs.contains($0.id) }.prefix(12))

        if let limit {
            let capped = Array(unique.prefix(limit))
            return Strip(
                visible: capped,
                overflowCount: max(0, unique.count - capped.count),
                idleZombies: zombies,
                dormantDrawer: filteredDormant
            )
        }
        return Strip(visible: unique, overflowCount: 0, idleZombies: zombies, dormantDrawer: filteredDormant)
    }

    private static func priority(_ actor: ActorSeen, connectedNames: Set<String>) -> Int {
        if actor.speaking { return 0 }
        let lifecycle = normalizedLifecycle(actor)
        if lifecycle == "active" { return 1 }
        if lifecycle == "idle_ready" { return 2 }
        if isOnCall(actor, connectedNames: connectedNames) { return 1 }
        if let work = actor.working_on, !work.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return 2 }
        return 3
    }
}

// MARK: - Shared Open-In Popover (Menu Bar + Floating Cursor)

/// The list of apps and terminals installed on this Mac that an AI's chat can open in, the one it is in now first.
/// Only the list: the panel and its triangle around it are the shared hover popover's.
public struct AgentOpenInPopover: View {
    /// The width of the whole panel, its margins included.
    public static let fixedWidth: CGFloat = 220
    /// Rows that fit before the list scrolls.
    private static let rowsBeforeScrolling = 7

    public let actorName: String
    public let harnesses: [InstalledHarnessItem]
    public var loading: Bool
    public var staticRender: Bool
    public var onToggleFavorite: ((String) -> Void)?
    public var onReorder: (([String]) -> Void)?
    public var onChatHere: (() -> Void)?
    public let onSelect: (InstalledHarnessItem) -> Void

    @Environment(\.livingAvatarStatic) private var avatarStatic

    public init(
        actorName: String,
        harnesses: [InstalledHarnessItem],
        loading: Bool = false,
        staticRender: Bool = false,
        onToggleFavorite: ((String) -> Void)? = nil,
        onReorder: (([String]) -> Void)? = nil,
        onChatHere: (() -> Void)? = nil,
        onSelect: @escaping (InstalledHarnessItem) -> Void
    ) {
        self.actorName = actorName
        self.harnesses = harnesses
        self.loading = loading
        self.staticRender = staticRender
        self.onToggleFavorite = onToggleFavorite
        self.onReorder = onReorder
        self.onChatHere = onChatHere
        self.onSelect = onSelect
    }

    /// Clean single-word precision badge derived from DATA `openPrecision` (with fallback to host/CLI).
    public static func precisionBadge(for item: InstalledHarnessItem) -> (label: String, highlighted: Bool)? {
        if let raw = item.openPrecision?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
           !raw.isEmpty {
            switch raw {
            case "exact_thread", "thread":
                return ("Thread", item.is_host)
            case "workspace_window", "workspace_app", "workspace", "folder":
                return ("Folder", item.is_host)
            case "terminal_resume", "terminal", "cli":
                return ("CLI", item.is_host)
            case "app_clipboard_fallback", "app":
                return ("App", item.is_host)
            default:
                return (raw.capitalized, item.is_host)
            }
        }
        if item.is_host {
            return ("Live", true)
        }
        if item.launch_kind == "terminal" {
            return ("CLI", false)
        }
        return nil
    }

    /// Pure reorder helper moving `movingID` to `destinationID`'s slot inside `currentIDs`.
    public static func reorderedIDs(from currentIDs: [String], movingID: String, to destinationID: String) -> [String]? {
        guard movingID != destinationID,
              let fromIndex = currentIDs.firstIndex(of: movingID),
              let toIndex = currentIDs.firstIndex(of: destinationID) else {
            return nil
        }
        var next = currentIDs
        let moved = next.remove(at: fromIndex)
        next.insert(moved, at: toIndex)
        return next
    }

    /// Pure step-reorder helper shifting `id` by `delta` (`-1` up, `+1` down).
    public static func movedIDs(from currentIDs: [String], id: String, delta: Int) -> [String]? {
        guard let idx = currentIDs.firstIndex(of: id) else { return nil }
        let target = idx + delta
        guard currentIDs.indices.contains(target), target != idx else { return nil }
        var next = currentIDs
        let moved = next.remove(at: idx)
        next.insert(moved, at: target)
        return next
    }

    @ViewBuilder
    private var harnessList: some View {
        let currentIDs = harnesses.map(\.id)
        VStack(alignment: .leading, spacing: 2) {
            ForEach(Array(harnesses.enumerated()), id: \.element.id) { index, item in
                let row = HarnessPickerRow(
                    item: item,
                    canMoveUp: onReorder != nil && index > 0,
                    canMoveDown: onReorder != nil && index + 1 < harnesses.count,
                    onToggleFavorite: onToggleFavorite.map { cb in { cb(item.id) } },
                    onMoveUp: onReorder.map { cb in
                        {
                            if let next = Self.movedIDs(from: currentIDs, id: item.id, delta: -1) {
                                cb(next)
                            }
                        }
                    },
                    onMoveDown: onReorder.map { cb in
                        {
                            if let next = Self.movedIDs(from: currentIDs, id: item.id, delta: 1) {
                                cb(next)
                            }
                        }
                    },
                    action: { onSelect(item) }
                )
                if let onReorder, !(staticRender || avatarStatic) {
                    row
                        .draggable(item.id)
                        .dropDestination(for: String.self) { dropped, _ in
                            guard let draggedID = dropped.first,
                                  let next = Self.reorderedIDs(from: currentIDs, movingID: draggedID, to: item.id) else {
                                return false
                            }
                            onReorder(next)
                            return true
                        }
                } else {
                    row
                }
            }
        }
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Text("Open \(ActiveActors.shortName(for: actorName)) in")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(Theme.Palette.ink2)
                    .lineLimit(1)
                Spacer(minLength: 4)
                if let onChatHere {
                    ScreenLookTactileButton(
                        title: "Chat here",
                        symbol: "bubble.left",
                        variant: .subtle,
                        accessibilityLabelText: "Chat here with \(ActiveActors.shortName(for: actorName))",
                        action: onChatHere
                    )
                }
            }
            .padding(.horizontal, 8)
            .padding(.top, 2)

            if loading && harnesses.isEmpty {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.small)
                    Text("Checking installed apps…")
                        .font(Theme.Typography.caption)
                        .foregroundStyle(Theme.Palette.ink3)
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 6)
            } else if harnesses.isEmpty {
                Text("No installed harnesses found")
                    .font(Theme.Typography.caption)
                    .foregroundStyle(Theme.Palette.ink3)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 6)
            } else if harnesses.count <= Self.rowsBeforeScrolling {
                // No scroll view for a short list: it would take its full height and leave a gap under the rows.
                harnessList
            } else if staticRender || avatarStatic {
                // ImageRenderer skips AppKit-backed NSScrollView; render the exact capped viewport directly for PNG proof.
                harnessList
                    .frame(maxHeight: 220, alignment: .top)
                    .clipped()
            } else {
                ScrollView(.vertical, showsIndicators: true) {
                    harnessList
                }
                .frame(height: 220)
            }
        }
        // The panel adds 8 on each side.
        .frame(width: Self.fixedWidth - 16)
    }
}

/// The "Open in" button. Its list opens as the pointer rests on it and stays while the pointer is on its way there or on it;
/// a click, the keyboard or a screen reader opens it and keeps it open. The delays are the shared hover popover's.
public struct OpenInButton: View {
    private let actorName: String
    private let shortName: String
    private let harnesses: [InstalledHarnessItem]
    private let loading: Bool
    /// True while the list is open, so whatever holds this button knows to stay.
    @Binding private var isPresented: Bool
    @ObservedObject private var group: ScreenLookHoverPopoverGroup
    private let onLoad: (() -> Void)?
    private let onSelect: (InstalledHarnessItem) -> Void

    @Environment(\.livingAvatarStatic) private var avatarStatic
    private static let popoverID = "open-in"

    public init(
        actorName: String,
        shortName: String,
        harnesses: [InstalledHarnessItem],
        loading: Bool,
        isPresented: Binding<Bool>,
        group: ScreenLookHoverPopoverGroup,
        onLoad: (() -> Void)? = nil,
        onSelect: @escaping (InstalledHarnessItem) -> Void
    ) {
        self.actorName = actorName
        self.shortName = shortName
        self.harnesses = harnesses
        self.loading = loading
        self._isPresented = isPresented
        self.group = group
        self.onLoad = onLoad
        self.onSelect = onSelect
    }

    /// What the list is made from: an open list is drawn again when this changes.
    private var contentStamp: [String] {
        [String(loading)] + harnesses.map { "\($0.id) \($0.name) \($0.isFavorite)" }
    }

    public var body: some View {
        ScreenLookTactileButton(
            title: "Open in",
            variant: .subtle,
            isOpen: isPresented,
            opensMenu: true,
            accessibilityLabelText: "Open \(shortName) in",
            action: { group.toggleClickPin(id: Self.popoverID) }
        )
        .screenLookHoverPopover(
            id: Self.popoverID,
            group: group,
            enabled: !avatarStatic,
            handlesTap: false,
            contentStamp: contentStamp
        ) {
            ScreenOpener.open("screen:xdive/actor-open-in-popover") {
                AgentOpenInPopover(actorName: actorName, harnesses: harnesses, loading: loading) { chosen in
                    group.dismissAll(recordWarmTimestamp: false)
                    onSelect(chosen)
                }
            }
        }
        .onChange(of: group.activeID) { _, active in
            let open = active == Self.popoverID
            if open { onLoad?() }
            if isPresented != open { isPresented = open }
        }
        .onChange(of: isPresented) { _, open in
            if !open { group.dismiss(id: Self.popoverID) }
        }
    }
}

private struct HarnessPickerRow: View {
    let item: InstalledHarnessItem
    var canMoveUp: Bool = false
    var canMoveDown: Bool = false
    var onToggleFavorite: (() -> Void)? = nil
    var onMoveUp: (() -> Void)? = nil
    var onMoveDown: (() -> Void)? = nil
    let action: () -> Void
    @ViewState private var hovered = false

    var body: some View {
        let badge = AgentOpenInPopover.precisionBadge(for: item)
        HStack(spacing: 4) {
            Button(action: action) {
                HStack(spacing: 8) {
                    ProviderLogoView(harness: item, size: 15)
                        .frame(width: 16, height: 16)
                    Text(item.name)
                        .font(.system(size: 12, weight: item.is_host ? .semibold : .medium))
                        .foregroundStyle(Theme.Palette.ink)
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    if let badge {
                        if badge.highlighted {
                            Text(badge.label)
                                .font(.system(size: 9.5, weight: .semibold))
                                .foregroundStyle(Theme.Palette.landed)
                                .padding(.horizontal, 5)
                                .padding(.vertical, 2)
                                .background(
                                    RoundedRectangle(cornerRadius: 4, style: .continuous)
                                        .fill(Theme.Palette.landedSoft)
                                )
                        } else {
                            Text(badge.label)
                                .font(.system(size: 9.5, weight: .medium))
                                .foregroundStyle(Theme.Palette.ink3)
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(TactilePressStyle())
            .accessibilityLabel("Open in \(item.name)")

            if hovered && (canMoveUp || canMoveDown) {
                HStack(spacing: ScreenLookControlMetrics.gap) {
                    if canMoveUp, let onMoveUp {
                        ScreenLookTactileButton(
                            symbol: "chevron.up",
                            variant: .subtle,
                            accessibilityLabelText: "Move \(item.name) up",
                            action: onMoveUp
                        )
                    }
                    if canMoveDown, let onMoveDown {
                        ScreenLookTactileButton(
                            symbol: "chevron.down",
                            variant: .subtle,
                            accessibilityLabelText: "Move \(item.name) down",
                            action: onMoveDown
                        )
                    }
                }
            }

            if let onToggleFavorite, item.isFavorite || hovered {
                ScreenLookTactileButton(
                    symbol: item.isFavorite ? "star.fill" : "star",
                    variant: .subtle,
                    tint: item.isFavorite ? Theme.Palette.hold : nil,
                    accessibilityLabelText: item.isFavorite ? "Unfavorite \(item.name)" : "Favorite \(item.name)",
                    action: onToggleFavorite
                )
            }
        }
        .padding(.horizontal, 8)
        .frame(height: 28)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: Theme.Radius.chip, style: .continuous)
                .fill(hovered ? Theme.Palette.glassHover : Color.clear)
        )
        .contentShape(RoundedRectangle(cornerRadius: Theme.Radius.chip, style: .continuous))
        .onHover { hovered = $0 }
    }
}

// MARK: - Shared Actor Detail Strip (Menu Bar + Floating Cursor)

/// Reusable compact detail strip for a selected agent, shared by BOTH the Menu Bar
/// and Floating On-Screen Actor Cursors/Avatars:
/// - Unmistakable **`On the call`** (emerald dot + `Kick`) vs **`Not on call yet`** (muted dot + 1-click `Invite`)
/// - **`Open in ⌄`** button (`OpenInButton`) whose list opens as the pointer rests on it
/// - Collapsible **`Message`** toggle revealing a single-line inline composer (`actor_steer`) with zero clutter when collapsed
/// - Pure `#FFFFFF` white light mode with unified `TactileButtonFace` controls and zero colored borders/checkmarks
public struct FocusedActorDetailStrip: View {
    public let actor: ActorSeen
    public var connectedNames: Set<String>
    public var installedHarnesses: [InstalledHarnessItem]
    public var loadingHarnesses: Bool
    public var inviteCopied: Bool
    public var isMuted: Bool
    @Binding public var openInPresented: Bool
    @Binding public var messageExpanded: Bool
    public var showActorNameInRow: Bool
    public var embeddedInCard: Bool
    public var initialMessageDraft: String
    public var onLoadHarnesses: (() -> Void)?
    public var onOpenIn: ((ActorSeen, InstalledHarnessItem) -> Void)?
    public var onSendMessage: ((ActorSeen, String) async -> Bool)?
    public var onDidSendMessage: (() -> Void)?
    public var onToggleMute: ((ActorSeen) -> Void)?
    public var onInvite: ((ActorSeen) -> Void)?
    public var onLeave: ((ActorSeen) -> Void)?
    public var onRename: ((ActorSeen) -> Void)?
    public var onViewSurface: ((ActorSeen) -> Void)?

    @ViewState private var messageDraft: String
    @ViewState private var sending: Bool = false
    @ViewState private var sentNotice: Bool = false
    @StateObject private var openInGroup = ScreenLookHoverPopoverGroup.xdive()

    private var canSendDraft: Bool {
        !sending && !messageDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
    @FocusState private var composerFocused: Bool
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.livingAvatarStatic) private var avatarStatic

    public init(
        actor: ActorSeen,
        connectedNames: Set<String> = [],
        installedHarnesses: [InstalledHarnessItem] = [],
        loadingHarnesses: Bool = false,
        inviteCopied: Bool = false,
        isMuted: Bool = false,
        openInPresented: Binding<Bool>,
        messageExpanded: Binding<Bool>,
        showActorNameInRow: Bool = true,
        embeddedInCard: Bool = false,
        initialMessageDraft: String = "",
        onLoadHarnesses: (() -> Void)? = nil,
        onOpenIn: ((ActorSeen, InstalledHarnessItem) -> Void)? = nil,
        onSendMessage: ((ActorSeen, String) async -> Bool)? = nil,
        onDidSendMessage: (() -> Void)? = nil,
        onToggleMute: ((ActorSeen) -> Void)? = nil,
        onInvite: ((ActorSeen) -> Void)? = nil,
        onLeave: ((ActorSeen) -> Void)? = nil,
        onRename: ((ActorSeen) -> Void)? = nil,
        onViewSurface: ((ActorSeen) -> Void)? = nil
    ) {
        self.actor = actor
        self.connectedNames = connectedNames
        self.installedHarnesses = installedHarnesses
        self.loadingHarnesses = loadingHarnesses
        self.inviteCopied = inviteCopied
        self.isMuted = isMuted
        self._openInPresented = openInPresented
        self._messageExpanded = messageExpanded
        self.showActorNameInRow = showActorNameInRow
        self.embeddedInCard = embeddedInCard
        self.initialMessageDraft = initialMessageDraft
        self.onLoadHarnesses = onLoadHarnesses
        self.onOpenIn = onOpenIn
        self.onSendMessage = onSendMessage
        self.onDidSendMessage = onDidSendMessage
        self.onToggleMute = onToggleMute
        self.onInvite = onInvite
        self.onLeave = onLeave
        self.onRename = onRename
        self.onViewSurface = onViewSurface
        self._messageDraft = ViewState(initialValue: initialMessageDraft)
    }

    private var onCall: Bool {
        ActiveActors.isOnCall(actor, connectedNames: connectedNames)
    }

    private var shortName: String {
        ActiveActors.shortName(for: actor.name)
    }

    private var inputFieldFill: Color {
        colorScheme == .dark ? Color.white.opacity(0.07) : Color.black.opacity(0.04)
    }

    private var stripWellFill: Color {
        colorScheme == .dark ? Color.white.opacity(0.055) : Color.black.opacity(0.032)
    }

    private func submitMessage() {
        let trimmed = messageDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !sending, let onSendMessage else { return }
        sending = true
        let target = actor
        Task { @MainActor in
            let ok = await onSendMessage(target, trimmed)
            sending = false
            if ok {
                messageDraft = ""
                sentNotice = true
                try? await Task.sleep(for: .milliseconds(900))
                sentNotice = false
                withAnimation(Theme.Motion.snappy) {
                    messageExpanded = false
                }
                onDidSendMessage?()
            }
        }
    }

    public var body: some View {
        let content = VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                if showActorNameInRow || !embeddedInCard {
                    Circle()
                        .fill(onCall ? Theme.Palette.landed : Theme.Palette.ink3.opacity(0.65))
                        .frame(width: 6, height: 6)
                        .accessibilityHidden(true)

                    VStack(alignment: .leading, spacing: 1) {
                        HStack(spacing: 5) {
                            if showActorNameInRow {
                                Text(shortName)
                                    .font(.system(size: 11, weight: .semibold))
                                    .foregroundStyle(Theme.Palette.ink)
                                    .lineLimit(1)
                                Text("·")
                                    .font(.system(size: 10.5))
                                    .foregroundStyle(Theme.Palette.ink3)
                            }
                            Text(ActiveActors.callStatusLabel(for: actor, connectedNames: connectedNames))
                                .font(.system(size: 10.5, weight: onCall ? .semibold : .medium))
                                .foregroundStyle(onCall ? Theme.Palette.landed : Theme.Palette.ink3)
                                .lineLimit(1)
                        }
                        if showActorNameInRow,
                           let work = actor.working_on?.trimmingCharacters(in: .whitespacesAndNewlines),
                           !work.isEmpty {
                            Text(work)
                                .font(Theme.Typography.caption)
                                .foregroundStyle(Theme.Palette.ink2)
                                .lineLimit(2)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .layoutPriority(0)

                    Spacer(minLength: 6)
                }

                HStack(spacing: 6) {
                    if onOpenIn != nil {
                        OpenInButton(
                            actorName: actor.name,
                            shortName: shortName,
                            harnesses: installedHarnesses,
                            loading: loadingHarnesses,
                            isPresented: $openInPresented,
                            group: openInGroup,
                            onLoad: onLoadHarnesses
                        ) { chosen in
                            onOpenIn?(actor, chosen)
                        }
                    }

                    if let onViewSurface {
                        ScreenLookTactileButton(
                            symbol: "rectangle.inset.filled.on.rectangle",
                            variant: .subtle,
                            tooltip: "View \(shortName)'s live surface",
                            accessibilityLabelText: "View \(shortName) live surface",
                            action: { onViewSurface(actor) }
                        )
                    }

                    if onSendMessage != nil {
                        ScreenLookTactileButton(
                            title: sentNotice ? "Sent" : nil,
                            symbol: sentNotice ? "checkmark" : "bubble.left",
                            variant: .subtle,
                            isOpen: messageExpanded,
                            tint: sentNotice ? Theme.Palette.landed : nil,
                            tooltip: "Message \(shortName)",
                            accessibilityLabelText: "Message \(shortName)",
                            action: {
                                withAnimation(Theme.Motion.snappy) {
                                    messageExpanded.toggle()
                                }
                            }
                        )
                    }

                    if let onToggleMute {
                        ScreenLookTactileButton(
                            symbol: isMuted ? "speaker.slash.fill" : "speaker.wave.2",
                            variant: .subtle,
                            isActive: isMuted,
                            tint: isMuted ? Theme.Palette.cutaway : nil,
                            tooltip: isMuted ? "Unmute \(shortName)'s voice" : "Mute \(shortName)'s voice",
                            accessibilityLabelText: isMuted ? "Unmute \(shortName)" : "Mute \(shortName)",
                            action: { onToggleMute(actor) }
                        )
                    }

                    if onCall {
                        if let onLeave {
                            ScreenLookTactileButton(
                                title: "Kick",
                                variant: .subtle,
                                tooltip: "Kick \(shortName) from this live call",
                                accessibilityLabelText: "Kick \(shortName) from call",
                                action: { onLeave(actor) }
                            )
                        } else if let onRename {
                            ScreenLookTactileButton(
                                title: "Rename",
                                variant: .subtle,
                                tooltip: "Rename \(actor.name)",
                                action: { onRename(actor) }
                            )
                        }
                    } else if let onInvite {
                        ScreenLookTactileButton(
                            title: inviteCopied ? "Copied invite" : "Invite",
                            variant: .subtle,
                            tooltip: "Copy 1-line call invite and attach installed harnesses",
                            accessibilityLabelText: inviteCopied ? "Copied invite" : "Invite \(shortName) to call",
                            action: { onInvite(actor) }
                        )
                    }
                }
                .fixedSize()
                .layoutPriority(1)
            }

            if messageExpanded, onSendMessage != nil {
                HStack(spacing: 6) {
                    Group {
                        if avatarStatic {
                            let display = messageDraft.isEmpty ? "Message \(shortName)…" : messageDraft
                            Text(display)
                                .font(.system(size: 12))
                                .foregroundStyle(messageDraft.isEmpty ? Theme.Palette.ink3 : Theme.Palette.ink)
                                .lineLimit(1)
                                .truncationMode(.tail)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        } else {
                            TextField("Message \(shortName)…", text: $messageDraft)
                                .textFieldStyle(.plain)
                                .font(.system(size: 12))
                                .foregroundStyle(Theme.Palette.ink)
                                .focused($composerFocused)
                                .onSubmit(submitMessage)
                                .disabled(sending)
                        }
                    }
                    .padding(.horizontal, 9)
                    .frame(height: 28)
                    .background(
                        RoundedRectangle(cornerRadius: Theme.Radius.chip, style: .continuous)
                            .fill(inputFieldFill)
                    )

                    ScreenLookTactileButton(
                        title: sending ? "…" : (sentNotice ? "Sent" : "Send"),
                        variant: canSendDraft ? .primary : .subtle,
                        accessibilityLabelText: "Send message to \(shortName)",
                        action: submitMessage
                    )
                    .disabled(!canSendDraft)
                }
                .transition(.opacity.combined(with: .move(edge: .top)))
                .onAppear {
                    DispatchQueue.main.async {
                        composerFocused = true
                    }
                }
            }
        }

        Group {
            if embeddedInCard {
                content
            } else {
                content
                    .padding(.horizontal, 10)
                    .padding(.vertical, 7)
                    .background(
                        RoundedRectangle(cornerRadius: Theme.Radius.chip, style: .continuous)
                            .fill(stripWellFill)
                    )
            }
        }
        .transition(.opacity.combined(with: .move(edge: .top)))
    }
}

/// Compact multi-target detail strip shown when 2+ live agents are selected in the popover.
/// Keeps the popover calm and uncluttered: summarizes targeted agents, offers 1-click inline
/// broadcast messaging, and lets the user return to ALL live agents in 1 click.
public struct MultiTargetActorDetailStrip: View {
    public let actors: [ActorSeen]
    @Binding public var messageExpanded: Bool
    public var onSendMessage: (([ActorSeen], String) async -> Bool)?
    public var onViewSurfaces: (([ActorSeen]) -> Void)?
    public var onTargetAll: () -> Void

    @ViewState private var messageDraft: String = ""
    @ViewState private var sending: Bool = false
    @ViewState private var sentNotice: Bool = false

    private var canSendDraft: Bool {
        !sending && !messageDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
    @FocusState private var composerFocused: Bool
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.livingAvatarStatic) private var avatarStatic

    public init(
        actors: [ActorSeen],
        messageExpanded: Binding<Bool>,
        onSendMessage: (([ActorSeen], String) async -> Bool)? = nil,
        onViewSurfaces: (([ActorSeen]) -> Void)? = nil,
        onTargetAll: @escaping () -> Void
    ) {
        self.actors = actors
        self._messageExpanded = messageExpanded
        self.onSendMessage = onSendMessage
        self.onViewSurfaces = onViewSurfaces
        self.onTargetAll = onTargetAll
    }

    private var summaryTitle: String {
        let names = actors.map { ActiveActors.shortName(for: $0.name) }
        if names.count <= 2 {
            return names.joined(separator: ", ")
        }
        return "Targeting \(actors.count) agents"
    }

    private var inputFieldFill: Color {
        colorScheme == .dark ? Color.white.opacity(0.07) : Color.black.opacity(0.04)
    }

    private var stripWellFill: Color {
        colorScheme == .dark ? Color.white.opacity(0.055) : Color.black.opacity(0.032)
    }

    private func submitMessage() {
        let trimmed = messageDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !sending, let onSendMessage else { return }
        sending = true
        let targets = actors
        Task { @MainActor in
            let ok = await onSendMessage(targets, trimmed)
            sending = false
            if ok {
                messageDraft = ""
                sentNotice = true
                try? await Task.sleep(for: .milliseconds(900))
                sentNotice = false
                withAnimation(Theme.Motion.snappy) {
                    messageExpanded = false
                }
            }
        }
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Circle()
                    .fill(Theme.Palette.canopy)
                    .frame(width: 6, height: 6)
                    .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 1) {
                    HStack(spacing: 5) {
                        Text(summaryTitle)
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(Theme.Palette.ink)
                            .lineLimit(1)
                        Text("·")
                            .font(.system(size: 10.5))
                            .foregroundStyle(Theme.Palette.ink3)
                        Text("\(actors.count) targeted")
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundStyle(Theme.Palette.canopy)
                            .lineLimit(1)
                    }
                    Text("Shift/⌘-click chips to adjust · voice & text go here")
                        .font(.system(size: 10, weight: .regular))
                        .foregroundStyle(Theme.Palette.ink3)
                        .lineLimit(1)
                }
                .layoutPriority(0)

                Spacer(minLength: 6)

                HStack(spacing: 4) {
                    if let onViewSurfaces {
                        ScreenLookTactileButton(
                            title: "View \(actors.count)",
                            symbol: "square.grid.2x2",
                            variant: .subtle,
                            tooltip: "Open \(actors.count) live surfaces side-by-side",
                            accessibilityLabelText: "View \(actors.count) surfaces",
                            action: { onViewSurfaces(actors) }
                        )
                    }

                    if onSendMessage != nil {
                        ScreenLookTactileButton(
                            symbol: "bubble.left",
                            variant: .subtle,
                            isOpen: messageExpanded,
                            tooltip: "Message \(actors.count) targeted agents",
                            accessibilityLabelText: "Message \(actors.count) targeted agents",
                            action: {
                                withAnimation(Theme.Motion.snappy) {
                                    messageExpanded.toggle()
                                }
                            }
                        )
                    }

                    ScreenLookTactileButton(
                        title: "All",
                        variant: .subtle,
                        tooltip: "Return to talking to all live agents",
                        accessibilityLabelText: "Target all agents",
                        action: onTargetAll
                    )
                }
                .fixedSize()
                .layoutPriority(1)
            }

            if messageExpanded, onSendMessage != nil {
                HStack(spacing: 6) {
                    Group {
                        if avatarStatic {
                            let display = messageDraft.isEmpty ? "Message \(actors.count) agents…" : messageDraft
                            Text(display)
                                .font(.system(size: 12))
                                .foregroundStyle(messageDraft.isEmpty ? Theme.Palette.ink3 : Theme.Palette.ink)
                                .lineLimit(1)
                                .truncationMode(.tail)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        } else {
                            TextField("Message \(actors.count) agents…", text: $messageDraft)
                                .textFieldStyle(.plain)
                                .font(.system(size: 12))
                                .foregroundStyle(Theme.Palette.ink)
                                .focused($composerFocused)
                                .onSubmit(submitMessage)
                                .disabled(sending)
                        }
                    }
                    .padding(.horizontal, 9)
                    .frame(height: 28)
                    .background(
                        RoundedRectangle(cornerRadius: Theme.Radius.chip, style: .continuous)
                            .fill(inputFieldFill)
                    )

                    ScreenLookTactileButton(
                        title: sending ? "…" : (sentNotice ? "Sent" : "Send"),
                        variant: canSendDraft ? .primary : .subtle,
                        accessibilityLabelText: "Send message to \(actors.count) agents",
                        action: submitMessage
                    )
                    .disabled(!canSendDraft)
                }
                .transition(.opacity.combined(with: .move(edge: .top)))
                .onAppear {
                    DispatchQueue.main.async {
                        composerFocused = true
                    }
                }
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(
            RoundedRectangle(cornerRadius: Theme.Radius.chip, style: .continuous)
                .fill(stripWellFill)
        )
        .transition(.opacity.combined(with: .move(edge: .top)))
    }
}

// MARK: - What the app does for a card opened at a cursor

public struct FloatingActorActionHandlers {
    public var onLoadHarnesses: ((ActorSeen) async -> [InstalledHarnessItem])?
    public var onOpenIn: ((ActorSeen, InstalledHarnessItem) -> Void)?
    public var onSendMessage: ((ActorSeen, String) async -> Bool)?
    public var onInvite: ((ActorSeen) -> Void)?
    public var onLeave: ((ActorSeen) -> Void)?
    public var onRename: ((ActorSeen) -> Void)?

    public init(
        onLoadHarnesses: ((ActorSeen) async -> [InstalledHarnessItem])? = nil,
        onOpenIn: ((ActorSeen, InstalledHarnessItem) -> Void)? = nil,
        onSendMessage: ((ActorSeen, String) async -> Bool)? = nil,
        onInvite: ((ActorSeen) -> Void)? = nil,
        onLeave: ((ActorSeen) -> Void)? = nil,
        onRename: ((ActorSeen) -> Void)? = nil
    ) {
        self.onLoadHarnesses = onLoadHarnesses
        self.onOpenIn = onOpenIn
        self.onSendMessage = onSendMessage
        self.onInvite = onInvite
        self.onLeave = onLeave
        self.onRename = onRename
    }
}

// MARK: - Pre-Click Ambient Activity Ring (Zero-Clutter Peripheral Presence)

/// Pure deterministic motion & visual parameters for an actor chip's peripheral avatar ring.
/// Communicates 4 distinct pre-click states with ZERO text badges or noisy `"LIVE"` pills:
/// - `idle`     -> calm neutral hairline ring (0 Hz, zero outer halo)
/// - `working`  -> subtle smooth living emerald pulse + rotating orbital activity sheen
/// - `needsYou` -> warm amber breathing pulse (peripheral attention without focus steal)
/// - `speaking` -> crisp canopy audio-reactive ring + acoustic wave echo
public struct ActorAmbientRingSpec: Equatable, Sendable {
    public let status: ActorAvatarStatus
    public let isAnimated: Bool
    public let frameInterval: TimeInterval
    public let innerStrokeWidth: CGFloat
    public let orbitalAngleDegrees: Double
    public let pulseScale: CGFloat
    public let haloOpacity: Double
    public let showsOrbitalSheen: Bool
    public let showsAmberPulse: Bool
    public let showsAudioEchoRing: Bool

    public static let workingOrbitPeriod: Double = 2.6
    public static let needsYouBreathPeriod: Double = 1.8
    public static let speakingWavePeriod: Double = 0.72

    public static func sample(
        status: ActorAvatarStatus,
        time: Double,
        speechLevel: Double = 0,
        reduceMotion: Bool = false
    ) -> ActorAmbientRingSpec {
        let safeTime = time.isFinite ? max(0, time) : 0
        let clampedSpeech = speechLevel.isFinite ? min(1.0, max(0.0, speechLevel)) : 0

        switch status {
        case .idle:
            return ActorAmbientRingSpec(
                status: .idle,
                isAnimated: false,
                frameInterval: 0,
                innerStrokeWidth: 1.0,
                orbitalAngleDegrees: 0,
                pulseScale: 1.0,
                haloOpacity: 0,
                showsOrbitalSheen: false,
                showsAmberPulse: false,
                showsAudioEchoRing: false
            )

        case .working:
            if reduceMotion {
                return ActorAmbientRingSpec(
                    status: .working,
                    isAnimated: false,
                    frameInterval: 0,
                    innerStrokeWidth: 1.5,
                    orbitalAngleDegrees: 45,
                    pulseScale: 1.04,
                    haloOpacity: 0.24,
                    showsOrbitalSheen: true,
                    showsAmberPulse: false,
                    showsAudioEchoRing: false
                )
            }
            let orbitPhase = (safeTime.truncatingRemainder(dividingBy: workingOrbitPeriod)) / workingOrbitPeriod
            let breath = 0.5 - 0.5 * cos(orbitPhase * 2.0 * .pi)
            return ActorAmbientRingSpec(
                status: .working,
                isAnimated: true,
                frameInterval: 1.0 / 24.0,
                innerStrokeWidth: 1.5,
                orbitalAngleDegrees: orbitPhase * 360.0,
                pulseScale: CGFloat(1.02 + 0.08 * breath),
                haloOpacity: 0.18 + 0.24 * (1.0 - breath * 0.45),
                showsOrbitalSheen: true,
                showsAmberPulse: false,
                showsAudioEchoRing: false
            )

        case .needsYou:
            if reduceMotion {
                return ActorAmbientRingSpec(
                    status: .needsYou,
                    isAnimated: false,
                    frameInterval: 0,
                    innerStrokeWidth: 1.75,
                    orbitalAngleDegrees: 0,
                    pulseScale: 1.08,
                    haloOpacity: 0.42,
                    showsOrbitalSheen: false,
                    showsAmberPulse: true,
                    showsAudioEchoRing: false
                )
            }
            let phase = (safeTime.truncatingRemainder(dividingBy: needsYouBreathPeriod)) / needsYouBreathPeriod
            let wave = 0.5 - 0.5 * cos(phase * 2.0 * .pi)
            return ActorAmbientRingSpec(
                status: .needsYou,
                isAnimated: true,
                frameInterval: 1.0 / 24.0,
                innerStrokeWidth: 1.75,
                orbitalAngleDegrees: 0,
                pulseScale: CGFloat(1.0 + 0.16 * wave),
                haloOpacity: 0.18 + 0.46 * (1.0 - wave * 0.65),
                showsOrbitalSheen: false,
                showsAmberPulse: true,
                showsAudioEchoRing: false
            )

        case .speaking:
            let harmonic = 0.5 + 0.5 * sin((safeTime / speakingWavePeriod) * 2.0 * .pi)
            let organicFloor = reduceMotion ? 0.42 : (0.34 + 0.36 * harmonic)
            let drive = max(clampedSpeech, organicFloor)
            if reduceMotion {
                return ActorAmbientRingSpec(
                    status: .speaking,
                    isAnimated: false,
                    frameInterval: 0,
                    innerStrokeWidth: 1.85,
                    orbitalAngleDegrees: 0,
                    pulseScale: 1.08,
                    haloOpacity: 0.44,
                    showsOrbitalSheen: false,
                    showsAmberPulse: false,
                    showsAudioEchoRing: true
                )
            }
            return ActorAmbientRingSpec(
                status: .speaking,
                isAnimated: true,
                frameInterval: 1.0 / 30.0,
                innerStrokeWidth: CGFloat(1.75 + 0.45 * drive),
                orbitalAngleDegrees: 0,
                pulseScale: CGFloat(1.03 + 0.15 * drive),
                haloOpacity: 0.24 + 0.48 * drive,
                showsOrbitalSheen: false,
                showsAmberPulse: false,
                showsAudioEchoRing: true
            )
        }
    }
}

/// Peripheral activity ring rendered strictly around the avatar circle.
/// Creates zero `TimelineView` overhead when `status == .idle` or when motion is paused.
public struct AmbientAvatarActivityRing: View {
    public let size: CGFloat
    public let status: ActorAvatarStatus
    public let speechLevel: Double

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.livingAvatarStatic) private var avatarStatic

    public init(size: CGFloat, status: ActorAvatarStatus, speechLevel: Double = 0) {
        self.size = size
        self.status = status
        self.speechLevel = speechLevel
    }

    public var body: some View {
        let paused = reduceMotion || avatarStatic
        let staticSpec = ActorAmbientRingSpec.sample(
            status: status,
            time: 0,
            speechLevel: speechLevel,
            reduceMotion: true
        )

        if status == .idle {
            EmptyView()
        } else if paused || !staticSpec.isAnimated && paused {
            ringLayer(for: staticSpec)
        } else {
            let interval = ActorAmbientRingSpec.sample(
                status: status,
                time: 0,
                speechLevel: speechLevel,
                reduceMotion: false
            ).frameInterval
            TimelineView(.periodic(from: .now, by: max(1.0 / 30.0, interval))) { ctx in
                let spec = ActorAmbientRingSpec.sample(
                    status: status,
                    time: ctx.date.timeIntervalSinceReferenceDate,
                    speechLevel: speechLevel,
                    reduceMotion: false
                )
                ringLayer(for: spec)
            }
        }
    }

    @ViewBuilder
    private func ringLayer(for spec: ActorAmbientRingSpec) -> some View {
        ZStack {
            if spec.showsOrbitalSheen {
                let emerald = Theme.Palette.landed
                let mintHighlight = colorScheme == .dark
                    ? Color(.sRGB, red: 0.62, green: 0.98, blue: 0.80, opacity: 1.0)
                    : Color(.sRGB, red: 0.20, green: 0.86, blue: 0.60, opacity: 1.0)

                Circle()
                    .stroke(emerald.opacity(spec.haloOpacity), lineWidth: 1.25)
                    .frame(width: size, height: size)
                    .scaleEffect(spec.pulseScale)

                Circle()
                    .strokeBorder(
                        AngularGradient(
                            gradient: Gradient(stops: [
                                .init(color: emerald.opacity(0.18), location: 0.0),
                                .init(color: emerald.opacity(0.45), location: 0.58),
                                .init(color: mintHighlight, location: 0.88),
                                .init(color: emerald.opacity(0.18), location: 1.0),
                            ]),
                            center: .center,
                            angle: .degrees(spec.orbitalAngleDegrees)
                        ),
                        lineWidth: spec.innerStrokeWidth
                    )
                    .frame(width: size, height: size)
            } else if spec.showsAmberPulse {
                let amber = ActorAvatarStatus.needsYou.ringColor
                Circle()
                    .stroke(amber.opacity(spec.haloOpacity), lineWidth: 1.75)
                    .frame(width: size, height: size)
                    .scaleEffect(spec.pulseScale)

                Circle()
                    .strokeBorder(amber, lineWidth: spec.innerStrokeWidth)
                    .frame(width: size, height: size)
            } else if spec.showsAudioEchoRing {
                let canopy = Theme.Palette.canopy
                Circle()
                    .stroke(canopy.opacity(spec.haloOpacity), lineWidth: 1.4)
                    .frame(width: size, height: size)
                    .scaleEffect(spec.pulseScale)

                Circle()
                    .strokeBorder(canopy, lineWidth: spec.innerStrokeWidth)
                    .frame(width: size, height: size)
            }
        }
        .frame(width: size, height: size)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

/// Drop-in identity stack combining `ActorIdentityStack` (`[Avatar]⫘[Harness]⫘[Model]`)
/// with the live pre-click `AmbientAvatarActivityRing` aligned strictly onto the avatar circle.
public struct AmbientActorIdentityStack: View {
    public let actorId: String
    public let size: CGFloat
    public let status: ActorAvatarStatus
    public let speechLevel: Double
    public let provider: String?
    public let harness: String?
    public let model: String?
    public let lookOverride: CGPoint?
    public let blinkOverride: Double?
    public let mouthOverride: Double?

    public init(
        actorId: String,
        size: CGFloat = 22,
        status: ActorAvatarStatus = .idle,
        speechLevel: Double = 0,
        provider: String? = nil,
        harness: String? = nil,
        model: String? = nil,
        lookOverride: CGPoint? = nil,
        blinkOverride: Double? = nil,
        mouthOverride: Double? = nil
    ) {
        self.actorId = actorId
        self.size = size
        self.status = status
        self.speechLevel = speechLevel
        self.provider = provider
        self.harness = harness
        self.model = model
        self.lookOverride = lookOverride
        self.blinkOverride = blinkOverride
        self.mouthOverride = mouthOverride
    }

    public var body: some View {
        ActorIdentityStack(
            actorId: actorId,
            size: size,
            status: status,
            speechLevel: speechLevel,
            provider: provider,
            harness: harness,
            model: model,
            lookOverride: lookOverride,
            blinkOverride: blinkOverride,
            mouthOverride: mouthOverride
        )
        .overlay(alignment: .leading) {
            AmbientAvatarActivityRing(
                size: size,
                status: status,
                speechLevel: speechLevel
            )
        }
    }
}
