import AppKit
import Combine
import ScreenLookMacChrome
import SwiftUI
import XdiveCore

// MARK: - Unified Tactile Surface Primitives (shared by Menu Bar & Floating Cursors)

/// Canonical Trillion `one-button-face` surface anatomy (`tools/ui/show/button/Button.tsx`):
/// ONE identical 5-layer tactile structure shared by Primary, Secondary, and lifted cards —
/// only the color tokens change (base fill, sheen, 1pt inset top highlight/bevel, 1pt outer edge, contact + drop shadow).
/// Never turns white light-mode controls yellow/beige: light-mode Secondary stays pure crisp `#FFFFFF`
/// with a subtle neutral-gray inset rim and outer edge.
public struct TactileButtonFace: View {
    public var primary: Bool
    public var pressed: Bool
    public var cornerRadius: CGFloat

    @Environment(\.colorScheme) private var colorScheme

    public init(primary: Bool = false, pressed: Bool = false, cornerRadius: CGFloat = Theme.Radius.button) {
        self.primary = primary
        self.pressed = pressed
        self.cornerRadius = cornerRadius
    }

    public var body: some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        let isDark = colorScheme == .dark

        let fillColor: Color = {
            if primary {
                return pressed ? Theme.Palette.canopyDeep : Theme.Palette.canopy
            }
            if isDark {
                return pressed ? Color(white: 0.17) : Color(white: 0.21)
            }
            // Light mode secondary stays pure crisp white (never yellow/beige)
            return pressed ? Color(white: 0.96) : Color.white
        }()

        let sheenTop: Color = primary ? Theme.Palette.buttonSheenTop : (isDark ? Color.white.opacity(0.06) : Color.white.opacity(0.0))
        let sheenBottom: Color = primary ? Theme.Palette.buttonSheenBottom : (isDark ? Color.black.opacity(0.08) : Color.black.opacity(0.025))

        // Identical 1pt inset top bevel anatomy as PrimaryButton, using crisp neutral-gray on pure white in light mode
        let insetHighlight: Color = {
            if primary {
                return pressed ? Theme.Palette.buttonPressedHighlight : Theme.Palette.buttonHighlight
            }
            if isDark {
                return pressed ? Color.white.opacity(0.10) : Color.white.opacity(0.24)
            }
            return pressed ? Color.black.opacity(0.04) : Color.black.opacity(0.09)
        }()

        let outerEdge: Color = {
            if primary { return Theme.Palette.buttonEdge }
            return isDark ? Color.black.opacity(0.45) : Color.black.opacity(0.14)
        }()

        let contactShadow: Color = primary ? Theme.Palette.buttonContact : (isDark ? Color.black.opacity(0.45) : Color.black.opacity(0.07))
        let dropShadow: Color = primary ? Theme.Palette.buttonShadow : (isDark ? Color.black.opacity(0.30) : Color.black.opacity(0.06))

        ZStack {
            shape.fill(fillColor)
                .shadow(color: contactShadow, radius: 0.5, y: 1)
                .shadow(color: dropShadow, radius: 4, y: 3)
            shape.fill(LinearGradient(colors: [sheenTop, sheenBottom], startPoint: .top, endPoint: .bottom))
            shape.inset(by: 0.5).stroke(insetHighlight, lineWidth: 1)
                .offset(y: 1)
                .mask(shape)
            shape.strokeBorder(outerEdge, lineWidth: 1)
        }
    }
}

public struct GlassSurfaceBackground: View {
    public var elevated: Bool
    public var hovered: Bool
    public var cornerRadius: CGFloat

    public init(elevated: Bool = false, hovered: Bool = false, cornerRadius: CGFloat = Theme.Radius.button) {
        self.elevated = elevated
        self.hovered = hovered
        self.cornerRadius = cornerRadius
    }

    public var body: some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        if elevated {
            TactileButtonFace(primary: false, pressed: false, cornerRadius: cornerRadius)
        } else {
            shape.fill(hovered ? Theme.Palette.glassHover : Theme.Palette.glassWell)
        }
    }
}

/// Asymmetric tactile press scale (0.97 text / 0.95 icon; 80ms press down, 150ms smooth-out release),
/// respecting Reduce Motion and disabling press squish when the control is disabled.
public struct TactilePressStyle: ButtonStyle {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.isEnabled) private var isEnabled

    public var isIcon: Bool

    public init(isIcon: Bool = false) {
        self.isIcon = isIcon
    }

    public var pressedScale: CGFloat {
        isIcon ? Theme.Motion.pressScaleIconValue : Theme.Motion.pressScaleValue
    }

    public func makeBody(configuration: Configuration) -> some View {
        let shouldScale = configuration.isPressed && isEnabled && !reduceMotion && !Theme.Motion.reduce
        configuration.label
            .scaleEffect(shouldScale ? pressedScale : 1.0)
            .opacity(configuration.isPressed && isEnabled ? 0.86 : 1.0)
            .animation(
                configuration.isPressed ? Theme.Motion.pressDown : Theme.Motion.pressRelease,
                value: configuration.isPressed
            )
    }
}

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
        if let range = trimmed.range(of: " in ") {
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
            if let supp = SupplementalProviderBadgeBrand.resolve(actorId: "", explicitProvider: explicitModel) {
                return supp.rawValue
            }
            if let brand = ProviderBrand.resolve(explicitModel),
               brand != .custom,
               brand.assetName != nil {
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
                if let supp = SupplementalProviderBadgeBrand.resolve(actorId: "", explicitProvider: explicitProv),
                   supp.rawValue != harnessSlug {
                    return supp.rawValue
                }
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
        if let resolvedModel, resolvedModel == harnessSlug {
            return (harnessSlug, nil)
        }
        return (harnessSlug, resolvedModel)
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

/// Reusable scrollable popover listing ONLY harnesses actually installed on this Mac,
/// each with its official `ProviderLogoView` and the actor's live host harness pinned first.
/// Shared 1:1 by both Menu Bar `TeammatesView`, `ActorHoverGlanceCard`, and floating cursors.
/// Renders inside a single unified `PopoverBubbleShape` (rounded-tip triangle nub + body)
/// with one seamless Screen Look fill so AppKit never paints a flat gray `NSPopover` triangle seam.
public struct AgentOpenInPopover: View {
    public static let fixedWidth: CGFloat = 220
    public static let cornerRadius: CGFloat = Theme.Radius.card
    public static let arrowWidth: CGFloat = 20
    public static let arrowHeight: CGFloat = 8
    public static let apexRadius: CGFloat = 2.5
    public static let baseFilletRadius: CGFloat = 4

    public let actorName: String
    public let harnesses: [InstalledHarnessItem]
    public var loading: Bool
    public var staticRender: Bool
    public var showArrow: Bool
    public var arrowEdge: Edge
    public var arrowOffsetX: CGFloat?
    public var onToggleFavorite: ((String) -> Void)?
    public var onReorder: (([String]) -> Void)?
    public var onChatHere: (() -> Void)?
    public let onSelect: (InstalledHarnessItem) -> Void

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.livingAvatarStatic) private var avatarStatic
    @ViewState private var chatHereHovered: Bool = false

    public init(
        actorName: String,
        harnesses: [InstalledHarnessItem],
        loading: Bool = false,
        staticRender: Bool = false,
        showArrow: Bool = false,
        arrowEdge: Edge = .top,
        arrowOffsetX: CGFloat? = nil,
        onToggleFavorite: ((String) -> Void)? = nil,
        onReorder: (([String]) -> Void)? = nil,
        onChatHere: (() -> Void)? = nil,
        onSelect: @escaping (InstalledHarnessItem) -> Void
    ) {
        self.actorName = actorName
        self.harnesses = harnesses
        self.loading = loading
        self.staticRender = staticRender
        self.showArrow = showArrow
        self.arrowEdge = arrowEdge
        self.arrowOffsetX = arrowOffsetX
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

    /// Unified seamless fill shared by both the rounded-tip triangle nub and popover body.
    private var surfaceFill: Color {
        Theme.Palette.popoverGlassBacking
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
        let activeArrowHeight: CGFloat = showArrow ? Self.arrowHeight : 0
        let bubbleShape = PopoverBubbleShape(
            cornerRadius: Self.cornerRadius,
            arrowWidth: Self.arrowWidth,
            arrowHeight: activeArrowHeight,
            arrowOffsetX: arrowOffsetX,
            apexRadius: Self.apexRadius,
            baseFilletRadius: Self.baseFilletRadius,
            arrowEdge: arrowEdge
        )

        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Text("Open \(ActiveActors.shortName(for: actorName)) in")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(Theme.Palette.ink2)
                    .lineLimit(1)
                Spacer(minLength: 4)
                if let onChatHere {
                    Button(action: onChatHere) {
                        HStack(spacing: 3) {
                            Image(systemName: "bubble.left")
                                .font(.system(size: 9.5, weight: .semibold))
                            Text("Chat here")
                                .font(.system(size: 10, weight: .medium))
                        }
                        .foregroundStyle(Theme.Palette.ink2)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2.5)
                        .background(
                            RoundedRectangle(cornerRadius: 5, style: .continuous)
                                .fill(chatHereHovered ? Theme.Palette.glassHover : Theme.Palette.glassWell)
                        )
                    }
                    .buttonStyle(TactilePressStyle())
                    .onHover { chatHereHovered = $0 }
                    .accessibilityLabel("Chat here with \(ActiveActors.shortName(for: actorName))")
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
            } else if staticRender || avatarStatic {
                // ImageRenderer skips AppKit-backed NSScrollView; render the exact capped viewport directly for PNG proof.
                harnessList
                    .frame(maxHeight: 220, alignment: .top)
                    .clipped()
            } else {
                ScrollView(.vertical, showsIndicators: true) {
                    harnessList
                }
                .frame(maxHeight: 220)
            }
        }
        .padding(.horizontal, 8)
        .padding(.top, 8 + (arrowEdge == .top ? activeArrowHeight : 0))
        .padding(.bottom, 8 + (arrowEdge == .bottom ? activeArrowHeight : 0))
        .frame(width: Self.fixedWidth)
        .background(bubbleShape.fill(surfaceFill))
        .clipShape(bubbleShape)
        .overlay(
            bubbleShape
                .strokeBorder(Theme.Palette.glassBorder, lineWidth: 0.75)
                .allowsHitTesting(false)
        )
        .contentShape(bubbleShape)
    }
}

/// Pure AppKit screen-space placement calculator for the borderless transparent
/// `OpenInPopoverPanel` so the seamless rounded-tip triangle nub stays aligned with
/// the `Open in ▾` button and the popover stays clamped inside `visibleFrame`.
public struct OpenInPopoverPlacement: Equatable {
    public static let screenEdgeMargin: CGFloat = 8
    public static let anchorGap: CGFloat = 2

    public let panelFrame: CGRect
    public let arrowEdge: Edge
    public let arrowOffsetX: CGFloat

    public init(panelFrame: CGRect, arrowEdge: Edge, arrowOffsetX: CGFloat) {
        self.panelFrame = panelFrame
        self.arrowEdge = arrowEdge
        self.arrowOffsetX = arrowOffsetX
    }

    public static func compute(
        bubbleSize: CGSize,
        buttonFrame: CGRect,
        visibleFrame: CGRect,
        edgeMargin: CGFloat = screenEdgeMargin,
        gap: CGFloat = anchorGap
    ) -> OpenInPopoverPlacement {
        let width = max(AgentOpenInPopover.fixedWidth, bubbleSize.width)
        let height = max(44, bubbleSize.height)

        let insetX: CGFloat = visibleFrame.width >= width + edgeMargin * 2 ? edgeMargin : 0
        let minAllowedX = visibleFrame.minX + insetX
        let maxAllowedX = visibleFrame.maxX - insetX - width
        let rawMinX = (buttonFrame.midX - width * 0.5).rounded()
        let bubbleMinX: CGFloat = minAllowedX <= maxAllowedX
            ? min(max(rawMinX, minAllowedX), maxAllowedX)
            : visibleFrame.minX

        // AppKit screen coordinates: origin is bottom-left.
        // Prefer dropping below the button (arrow on .top pointing up at buttonFrame.midX).
        let belowMinY = (buttonFrame.minY - gap - height).rounded()
        let aboveMinY = (buttonFrame.maxY + gap).rounded()
        let fitsBelow = belowMinY >= visibleFrame.minY + edgeMargin
        let fitsAbove = aboveMinY + height <= visibleFrame.maxY - edgeMargin

        let arrowEdge: Edge
        let bubbleMinY: CGFloat
        if fitsBelow || !fitsAbove {
            arrowEdge = .top
            let clampedY = max(visibleFrame.minY + edgeMargin, min(belowMinY, visibleFrame.maxY - edgeMargin - height))
            bubbleMinY = clampedY
        } else {
            arrowEdge = .bottom
            let clampedY = max(visibleFrame.minY + edgeMargin, min(aboveMinY, visibleFrame.maxY - edgeMargin - height))
            bubbleMinY = clampedY
        }

        let rawArrowX = buttonFrame.midX - bubbleMinX
        let clampedArrowX = PopoverBubbleShape.clampedArrowOffsetX(
            rawArrowX,
            in: width,
            cornerRadius: AgentOpenInPopover.cornerRadius,
            arrowWidth: AgentOpenInPopover.arrowWidth,
            baseFilletRadius: AgentOpenInPopover.baseFilletRadius
        )

        return OpenInPopoverPlacement(
            panelFrame: CGRect(x: bubbleMinX, y: bubbleMinY, width: width, height: height),
            arrowEdge: arrowEdge,
            arrowOffsetX: clampedArrowX
        )
    }
}

/// Borderless, transparent, non-activating `NSPanel` hosting `AgentOpenInPopover`
/// with a unified `PopoverBubbleShape` (no AppKit `NSPopover` gray triangle seam).
public final class OpenInPopoverPanel: NSPanel {
    public var onDismiss: (() -> Void)?

    public init(contentRect: CGRect) {
        super.init(
            contentRect: contentRect,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        isReleasedWhenClosed = false
        hidesOnDeactivate = false
        becomesKeyOnlyIfNeeded = true
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        sharingType = .readOnly
    }

    public override var canBecomeKey: Bool { true }
    public override var canBecomeMain: Bool { false }

    public override func cancelOperation(_ sender: Any?) {
        onDismiss?()
    }

    public override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 { // Escape
            onDismiss?()
            return
        }
        super.keyDown(with: event)
    }

    public override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if flags == .command, event.charactersIgnoringModifiers?.lowercased() == "w" {
            onDismiss?()
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    public override func sendEvent(_ event: NSEvent) {
        if OverlayPanel.dropsInjected(event.type, event.cgEvent) { return }
        super.sendEvent(event)
    }
}

private final class OpenInPopoverLiveState: ObservableObject {
    @Published var actorName: String
    @Published var harnesses: [InstalledHarnessItem]
    @Published var loading: Bool
    @Published var arrowEdge: Edge = .top
    @Published var arrowOffsetX: CGFloat? = nil
    @Published var isVisible: Bool = false
    @Published var isClosing: Bool = false

    init(actorName: String, harnesses: [InstalledHarnessItem], loading: Bool) {
        self.actorName = actorName
        self.harnesses = harnesses
        self.loading = loading
    }
}

public extension OpenInPopoverPlacement {
    /// Caret-tip `UnitPoint` for scaling `PopoverBubbleShape` directly out of its trigger anchor.
    static func scaleAnchor(arrowEdge: Edge, arrowOffsetX: CGFloat?, width: CGFloat) -> UnitPoint {
        let clampedWidth = max(1, width)
        let normalizedX = min(max((arrowOffsetX ?? (clampedWidth * 0.5)) / clampedWidth, 0.08), 0.92)
        let y: CGFloat = arrowEdge == .top ? 0.0 : 1.0
        return UnitPoint(x: normalizedX, y: y)
    }
}

private struct OpenInPopoverHostView: View {
    @ObservedObject var state: OpenInPopoverLiveState
    let onSelect: (InstalledHarnessItem) -> Void
    let onSizeChange: (CGSize) -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let reduced = reduceMotion || Theme.Motion.reduce
        let hiddenScale: CGFloat = reduced
            ? 1.0
            : (state.isClosing ? Theme.Motion.surfacePreScaleDropdownExit : Theme.Motion.surfacePreScaleDropdown)
        let anchor = OpenInPopoverPlacement.scaleAnchor(
            arrowEdge: state.arrowEdge,
            arrowOffsetX: state.arrowOffsetX,
            width: AgentOpenInPopover.fixedWidth
        )

        AgentOpenInPopover(
            actorName: state.actorName,
            harnesses: state.harnesses,
            loading: state.loading,
            showArrow: true,
            arrowEdge: state.arrowEdge,
            arrowOffsetX: state.arrowOffsetX,
            onSelect: onSelect
        )
        .scaleEffect(state.isVisible ? 1.0 : hiddenScale, anchor: anchor)
        .opacity(state.isVisible ? 1.0 : 0.0)
        .animation(
            state.isVisible ? Theme.Motion.overlayEnter : Theme.Motion.overlayExit,
            value: state.isVisible
        )
        .onGeometryChange(for: CGSize.self, of: { $0.size }) { size in
            guard size.width > 10, size.height > 10 else { return }
            onSizeChange(size)
        }
    }
}

private final class OpenInAnchorNSView: NSView {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

private struct OpenInBubblePopoverAnchor: NSViewRepresentable {
    @Binding var isPresented: Bool
    let actorName: String
    let harnesses: [InstalledHarnessItem]
    let loading: Bool
    let onSelect: (InstalledHarnessItem) -> Void

    final class Coordinator {
        weak var anchorView: NSView?
        var panel: OpenInPopoverPanel?
        var liveState: OpenInPopoverLiveState?
        var lastBubbleSize = CGSize(width: AgentOpenInPopover.fixedWidth, height: 140)
        var monitors: [Any] = []
        var parentCloseObserver: NSObjectProtocol?
        var onDismissBinding: (() -> Void)?
        var onSelectCallback: ((InstalledHarnessItem) -> Void)?
        var exitWorkItem: DispatchWorkItem?

        deinit {
            dismissPanel(notifyBinding: false, animated: false)
        }

        func sync(
            isPresented: Bool,
            actorName: String,
            harnesses: [InstalledHarnessItem],
            loading: Bool,
            onSelect: @escaping (InstalledHarnessItem) -> Void,
            onDismissBinding: @escaping () -> Void
        ) {
            self.onSelectCallback = onSelect
            self.onDismissBinding = onDismissBinding

            if let liveState {
                if liveState.actorName != actorName { liveState.actorName = actorName }
                if liveState.harnesses != harnesses { liveState.harnesses = harnesses }
                if liveState.loading != loading { liveState.loading = loading }
            }

            if isPresented {
                if panel == nil {
                    presentPanel(actorName: actorName, harnesses: harnesses, loading: loading)
                } else {
                    reposition(bubbleSize: lastBubbleSize)
                }
            } else if panel != nil {
                dismissPanel(notifyBinding: false)
            }
        }

        private func anchorScreenFrame() -> (frame: CGRect, window: NSWindow)? {
            guard let view = anchorView, let window = view.window else { return nil }
            let inWindow = view.convert(view.bounds, to: nil)
            let onScreen = window.convertToScreen(inWindow)
            return (onScreen, window)
        }

        private func screenVisibleFrame(for buttonFrame: CGRect, parentWindow: NSWindow) -> CGRect {
            let center = CGPoint(x: buttonFrame.midX, y: buttonFrame.midY)
            if let match = NSScreen.screens.first(where: { $0.frame.contains(center) }) {
                return match.visibleFrame
            }
            return parentWindow.screen?.visibleFrame ?? NSScreen.main?.visibleFrame ?? CGRect(x: 0, y: 0, width: 1440, height: 900)
        }

        private func presentPanel(actorName: String, harnesses: [InstalledHarnessItem], loading: Bool) {
            guard let (buttonFrame, parentWindow) = anchorScreenFrame() else { return }
            let visibleFrame = screenVisibleFrame(for: buttonFrame, parentWindow: parentWindow)

            let state = OpenInPopoverLiveState(actorName: actorName, harnesses: harnesses, loading: loading)
            self.liveState = state

            let hostView = OpenInPopoverHostView(
                state: state,
                onSelect: { [weak self] chosen in
                    self?.dismissPanel(notifyBinding: true)
                    self?.onSelectCallback?(chosen)
                },
                onSizeChange: { [weak self] newSize in
                    self?.reposition(bubbleSize: newSize)
                }
            )
            let host = NSHostingController(rootView: hostView)
            host.sizingOptions = [.preferredContentSize]
            host.view.wantsLayer = true
            host.view.layer?.backgroundColor = NSColor.clear.cgColor

            let measured = host.sizeThatFits(in: CGSize(width: AgentOpenInPopover.fixedWidth, height: 320))
            let initialSize = CGSize(
                width: AgentOpenInPopover.fixedWidth,
                height: max(56, min(300, measured.height))
            )
            lastBubbleSize = initialSize

            let placement = OpenInPopoverPlacement.compute(
                bubbleSize: initialSize,
                buttonFrame: buttonFrame,
                visibleFrame: visibleFrame
            )
            state.arrowEdge = placement.arrowEdge
            state.arrowOffsetX = placement.arrowOffsetX

            let p = OpenInPopoverPanel(contentRect: placement.panelFrame)
            p.appearance = parentWindow.appearance
            p.level = NSWindow.Level(rawValue: max(parentWindow.level.rawValue, NSWindow.Level.popUpMenu.rawValue))
            p.onDismiss = { [weak self] in
                self?.dismissPanel(notifyBinding: true)
            }
            p.contentViewController = host
            p.setFrame(placement.panelFrame, display: true)
            parentWindow.addChildWindow(p, ordered: .above)
            p.orderFront(nil)
            p.invalidateShadow()
            OwnWindows.set(p.windowNumber, ignoresMouseEvents: false)
            self.panel = p

            state.isClosing = false
            DispatchQueue.main.async { [weak state] in
                state?.isVisible = true
            }

            installMonitors(panel: p, parentWindow: parentWindow)
        }

        private func reposition(bubbleSize: CGSize) {
            guard let p = panel, let liveState, let (buttonFrame, parentWindow) = anchorScreenFrame() else { return }
            let cleanSize = CGSize(
                width: AgentOpenInPopover.fixedWidth,
                height: max(56, min(300, bubbleSize.height))
            )
            lastBubbleSize = cleanSize
            let visibleFrame = screenVisibleFrame(for: buttonFrame, parentWindow: parentWindow)
            let placement = OpenInPopoverPlacement.compute(
                bubbleSize: cleanSize,
                buttonFrame: buttonFrame,
                visibleFrame: visibleFrame
            )
            if liveState.arrowEdge != placement.arrowEdge {
                liveState.arrowEdge = placement.arrowEdge
            }
            if liveState.arrowOffsetX != placement.arrowOffsetX {
                liveState.arrowOffsetX = placement.arrowOffsetX
            }
            if abs(p.frame.origin.x - placement.panelFrame.origin.x) > 0.5
                || abs(p.frame.origin.y - placement.panelFrame.origin.y) > 0.5
                || abs(p.frame.size.width - placement.panelFrame.size.width) > 0.5
                || abs(p.frame.size.height - placement.panelFrame.size.height) > 0.5 {
                p.setFrame(placement.panelFrame, display: true)
                p.invalidateShadow()
            }
        }

        private func installMonitors(panel: OpenInPopoverPanel, parentWindow: NSWindow) {
            removeMonitors()
            let mask: NSEvent.EventTypeMask = [.leftMouseDown, .rightMouseDown, .otherMouseDown]
            if let global = NSEvent.addGlobalMonitorForEvents(matching: mask, handler: { [weak self] _ in
                self?.dismissPanel(notifyBinding: true)
            }) {
                monitors.append(global)
            }
            if let local = NSEvent.addLocalMonitorForEvents(matching: mask, handler: { [weak self, weak panel] event in
                guard let self, let panel, panel.isVisible else { return event }
                if event.window === panel { return event }
                let mouseLoc = NSEvent.mouseLocation
                if panel.frame.contains(mouseLoc) { return event }
                if let (btnFrame, _) = self.anchorScreenFrame(), btnFrame.contains(mouseLoc) {
                    // Let the Open in button's own toggle handle closing cleanly without double-toggling.
                    return event
                }
                self.dismissPanel(notifyBinding: true)
                return event
            }) {
                monitors.append(local)
            }
            if let keyMon = NSEvent.addLocalMonitorForEvents(matching: .keyDown, handler: { [weak self, weak panel] event in
                guard let self, let panel, panel.isVisible else { return event }
                if event.keyCode == 53 { // Escape
                    self.dismissPanel(notifyBinding: true)
                    return nil
                }
                return event
            }) {
                monitors.append(keyMon)
            }
            parentCloseObserver = NotificationCenter.default.addObserver(
                forName: NSWindow.willCloseNotification,
                object: parentWindow,
                queue: .main
            ) { [weak self] _ in
                self?.dismissPanel(notifyBinding: true)
            }
        }

        private func removeMonitors() {
            for m in monitors { NSEvent.removeMonitor(m) }
            monitors.removeAll()
            if let obs = parentCloseObserver {
                NotificationCenter.default.removeObserver(obs)
                parentCloseObserver = nil
            }
        }

        func dismissPanel(notifyBinding: Bool, animated: Bool = true) {
            exitWorkItem?.cancel()
            exitWorkItem = nil
            removeMonitors()

            let closingPanel = panel
            let closingState = liveState
            panel = nil
            liveState = nil

            if let p = closingPanel {
                OwnWindows.set(p.windowNumber, ignoresMouseEvents: true)
                p.ignoresMouseEvents = true
                if animated, let state = closingState, state.isVisible {
                    state.isClosing = true
                    state.isVisible = false
                    let work = DispatchWorkItem { [weak p] in
                        guard let p else { return }
                        if let parent = p.parent {
                            parent.removeChildWindow(p)
                        }
                        p.orderOut(nil)
                    }
                    exitWorkItem = work
                    let exitDelay = Theme.Motion.reduce ? Theme.Motion.reducedDuration : Theme.Duration.overlayExit
                    DispatchQueue.main.asyncAfter(deadline: .now() + exitDelay, execute: work)
                } else {
                    if let parent = p.parent {
                        parent.removeChildWindow(p)
                    }
                    p.orderOut(nil)
                }
            }

            if notifyBinding {
                DispatchQueue.main.async { [weak self] in
                    self?.onDismissBinding?()
                }
            }
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> OpenInAnchorNSView {
        let view = OpenInAnchorNSView(frame: .zero)
        context.coordinator.anchorView = view
        return view
    }

    func updateNSView(_ nsView: OpenInAnchorNSView, context: Context) {
        context.coordinator.anchorView = nsView
        let presented = isPresented
        let name = actorName
        let items = harnesses
        let isLoading = loading
        let select = onSelect
        let dismissBinding = {
            if isPresented {
                isPresented = false
            }
        }
        DispatchQueue.main.async {
            context.coordinator.sync(
                isPresented: presented,
                actorName: name,
                harnesses: items,
                loading: isLoading,
                onSelect: select,
                onDismissBinding: dismissBinding
            )
        }
    }

    static func dismantleNSView(_ nsView: OpenInAnchorNSView, coordinator: Coordinator) {
        coordinator.dismissPanel(notifyBinding: false)
    }
}

private struct OpenInBubblePopoverModifier: ViewModifier {
    @Binding var isPresented: Bool
    let actorName: String
    let harnesses: [InstalledHarnessItem]
    let loading: Bool
    let onSelect: (InstalledHarnessItem) -> Void
    @Environment(\.livingAvatarStatic) private var avatarStatic

    func body(content: Content) -> some View {
        if avatarStatic {
            content
        } else {
            content.background(
                OpenInBubblePopoverAnchor(
                    isPresented: $isPresented,
                    actorName: actorName,
                    harnesses: harnesses,
                    loading: loading,
                    onSelect: onSelect
                )
            )
        }
    }
}

private extension View {
    func openInBubblePopover(
        isPresented: Binding<Bool>,
        actorName: String,
        harnesses: [InstalledHarnessItem],
        loading: Bool,
        onSelect: @escaping (InstalledHarnessItem) -> Void
    ) -> some View {
        modifier(
            OpenInBubblePopoverModifier(
                isPresented: isPresented,
                actorName: actorName,
                harnesses: harnesses,
                loading: loading,
                onSelect: onSelect
            )
        )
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
                    ProviderLogoView(provider: item.provider, size: 15)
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
                HStack(spacing: 1) {
                    if canMoveUp, let onMoveUp {
                        Button(action: onMoveUp) {
                            Image(systemName: "chevron.up")
                                .font(.system(size: 8.5, weight: .semibold))
                                .foregroundStyle(Theme.Palette.ink3)
                                .frame(width: 15, height: 18)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(TactilePressStyle(isIcon: true))
                        .accessibilityLabel("Move \(item.name) up")
                    }
                    if canMoveDown, let onMoveDown {
                        Button(action: onMoveDown) {
                            Image(systemName: "chevron.down")
                                .font(.system(size: 8.5, weight: .semibold))
                                .foregroundStyle(Theme.Palette.ink3)
                                .frame(width: 15, height: 18)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(TactilePressStyle(isIcon: true))
                        .accessibilityLabel("Move \(item.name) down")
                    }
                }
            }

            if let onToggleFavorite, item.isFavorite || hovered {
                Button(action: onToggleFavorite) {
                    Image(systemName: item.isFavorite ? "star.fill" : "star")
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(item.isFavorite ? Theme.Palette.hold : Theme.Palette.ink3)
                        .frame(width: 18, height: 18)
                        .contentShape(Rectangle())
                }
                .buttonStyle(TactilePressStyle(isIcon: true))
                .accessibilityLabel(item.isFavorite ? "Unfavorite \(item.name)" : "Favorite \(item.name)")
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
/// - **`Open in ⌄`** button presenting the scrollable `AgentOpenInPopover` (`Button` + `.popover`, never `Menu`)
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
    @ViewState private var openInHovered: Bool = false
    @ViewState private var msgHovered: Bool = false
    @ViewState private var muteHovered: Bool = false
    @ViewState private var viewSurfaceHovered: Bool = false
    @ViewState private var callActionHovered: Bool = false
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
                        Button {
                            onLoadHarnesses?()
                            openInPresented.toggle()
                        } label: {
                            HStack(spacing: 3) {
                                Text("Open in")
                                    .font(.system(size: 11, weight: .medium))
                                Image(systemName: "chevron.down")
                                    .font(.system(size: 8, weight: .semibold))
                            }
                            .foregroundStyle(openInPresented || openInHovered ? Theme.Palette.ink : Theme.Palette.ink2)
                            .padding(.horizontal, 7)
                            .frame(height: 24)
                            .buttonFace(primary: false, pressed: openInPresented, cornerRadius: Theme.Radius.chip)
                        }
                        .buttonStyle(TactilePressStyle())
                        .onHover { openInHovered = $0 }
                        .openInBubblePopover(
                            isPresented: $openInPresented,
                            actorName: actor.name,
                            harnesses: installedHarnesses,
                            loading: loadingHarnesses
                        ) { chosen in
                            openInPresented = false
                            onOpenIn?(actor, chosen)
                        }
                        .xdiveTooltip("Open \(shortName) in an installed app or terminal", visibleTriggerLabel: "Open in")
                        .accessibilityLabel("Open \(shortName) in")
                    }

                    if let onViewSurface {
                        Button {
                            onViewSurface(actor)
                        } label: {
                            Image(systemName: "rectangle.inset.filled.on.rectangle")
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(viewSurfaceHovered ? Theme.Palette.ink : Theme.Palette.ink2)
                                .frame(minWidth: 26, minHeight: 24)
                                .frame(height: 24)
                                .buttonFace(primary: false, pressed: false, cornerRadius: Theme.Radius.chip)
                        }
                        .buttonStyle(TactilePressStyle())
                        .onHover { viewSurfaceHovered = $0 }
                        .xdiveTooltip("View \(shortName)'s live surface")
                        .accessibilityLabel("View \(shortName) live surface")
                    }

                    if onSendMessage != nil {
                        Button {
                            withAnimation(Theme.Motion.snappy) {
                                messageExpanded.toggle()
                            }
                        } label: {
                            HStack(spacing: 4) {
                                Image(systemName: sentNotice ? "checkmark" : "bubble.left")
                                    .font(.system(size: 10, weight: .semibold))
                                if sentNotice {
                                    Text("Sent")
                                        .font(.system(size: 10.5, weight: .medium))
                                        .fixedSize()
                                }
                            }
                            .foregroundStyle(sentNotice ? Theme.Palette.landed : (messageExpanded || msgHovered ? Theme.Palette.ink : Theme.Palette.ink2))
                            .padding(.horizontal, sentNotice ? 7 : 0)
                            .frame(minWidth: 26, minHeight: 24)
                            .frame(height: 24)
                            .buttonFace(primary: false, pressed: messageExpanded, cornerRadius: Theme.Radius.chip)
                        }
                        .buttonStyle(TactilePressStyle())
                        .onHover { msgHovered = $0 }
                        .xdiveTooltip("Message \(shortName)")
                        .accessibilityLabel("Message \(shortName)")
                    }

                    if let onToggleMute {
                        Button {
                            onToggleMute(actor)
                        } label: {
                            Image(systemName: isMuted ? "speaker.slash.fill" : "speaker.wave.2")
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(isMuted ? Theme.Palette.cutaway : (muteHovered ? Theme.Palette.ink : Theme.Palette.ink2))
                                .frame(minWidth: 26, minHeight: 24)
                                .frame(height: 24)
                                .buttonFace(primary: false, pressed: isMuted, cornerRadius: Theme.Radius.chip)
                        }
                        .buttonStyle(TactilePressStyle())
                        .onHover { muteHovered = $0 }
                        .xdiveTooltip(isMuted ? "Unmute \(shortName)'s voice" : "Mute \(shortName)'s voice")
                        .accessibilityLabel(isMuted ? "Unmute \(shortName)" : "Mute \(shortName)")
                    }

                    if onCall {
                        if let onLeave {
                            Button {
                                onLeave(actor)
                            } label: {
                                Text("Kick")
                                    .font(.system(size: 11, weight: .medium))
                                    .foregroundStyle(callActionHovered ? Theme.Palette.cutaway : Theme.Palette.ink2)
                                    .padding(.horizontal, 7)
                                    .frame(height: 24)
                                    .buttonFace(primary: false, pressed: false, cornerRadius: Theme.Radius.chip)
                            }
                            .buttonStyle(TactilePressStyle())
                            .onHover { callActionHovered = $0 }
                            .xdiveTooltip("Kick \(shortName) from this live call", visibleTriggerLabel: "Kick")
                            .accessibilityLabel("Kick \(shortName) from call")
                        } else if let onRename {
                            Button("Rename") { onRename(actor) }
                                .buttonStyle(LinkButton(color: Theme.Palette.ink2))
                                .xdiveTooltip("Rename \(actor.name)", visibleTriggerLabel: "Rename")
                        }
                    } else if let onInvite {
                        Button {
                            onInvite(actor)
                        } label: {
                            Text(inviteCopied ? "Copied invite" : "Invite")
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(Theme.Palette.ink)
                                .padding(.horizontal, 8)
                                .frame(height: 24)
                                .buttonFace(primary: false, pressed: false, cornerRadius: Theme.Radius.chip)
                        }
                        .buttonStyle(TactilePressStyle())
                        .xdiveTooltip("Copy 1-line call invite and attach installed harnesses", visibleTriggerLabel: inviteCopied ? "Copied invite" : "Invite")
                        .accessibilityLabel(inviteCopied ? "Copied invite" : "Invite \(shortName) to call")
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
                    .overlay(
                        RoundedRectangle(cornerRadius: Theme.Radius.chip, style: .continuous)
                            .strokeBorder(Theme.Palette.glassBorder, lineWidth: 0.5)
                    )

                    Button(action: submitMessage) {
                        Text(sending ? "…" : (sentNotice ? "Sent" : "Send"))
                            .font(.system(size: 11.5, weight: .semibold))
                            .foregroundStyle(Theme.Palette.ink)
                            .padding(.horizontal, 10)
                            .frame(height: 28)
                            .buttonFace(primary: false, pressed: false, cornerRadius: Theme.Radius.chip)
                    }
                    .buttonStyle(TactilePressStyle())
                    .disabled(sending || messageDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    .accessibilityLabel("Send message to \(shortName)")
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
                    .overlay(
                        RoundedRectangle(cornerRadius: Theme.Radius.chip, style: .continuous)
                            .strokeBorder(Theme.Palette.glassBorder, lineWidth: 0.5)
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
    @ViewState private var msgHovered: Bool = false
    @ViewState private var viewHovered: Bool = false
    @ViewState private var allHovered: Bool = false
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
                        Button {
                            onViewSurfaces(actors)
                        } label: {
                            HStack(spacing: 3) {
                                Image(systemName: "square.grid.2x2")
                                    .font(.system(size: 9.5, weight: .semibold))
                                Text("View \(actors.count)")
                                    .font(.system(size: 11, weight: .medium))
                            }
                            .foregroundStyle(viewHovered ? Theme.Palette.ink : Theme.Palette.ink2)
                            .padding(.horizontal, 7)
                            .frame(height: 24)
                            .buttonFace(primary: false, pressed: false, cornerRadius: Theme.Radius.chip)
                        }
                        .buttonStyle(TactilePressStyle())
                        .onHover { viewHovered = $0 }
                        .xdiveTooltip("Open \(actors.count) live surfaces side-by-side", visibleTriggerLabel: "View \(actors.count)")
                        .accessibilityLabel("View \(actors.count) surfaces")
                    }

                    if onSendMessage != nil {
                        Button {
                            withAnimation(Theme.Motion.snappy) {
                                messageExpanded.toggle()
                            }
                        } label: {
                            Image(systemName: "bubble.left")
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(messageExpanded || msgHovered ? Theme.Palette.ink : Theme.Palette.ink2)
                                .frame(minWidth: 26, minHeight: 24)
                                .frame(height: 24)
                                .buttonFace(primary: false, pressed: messageExpanded, cornerRadius: Theme.Radius.chip)
                        }
                        .buttonStyle(TactilePressStyle())
                        .onHover { msgHovered = $0 }
                        .xdiveTooltip("Message \(actors.count) targeted agents")
                        .accessibilityLabel("Message \(actors.count) targeted agents")
                    }

                    Button(action: onTargetAll) {
                        Text("All")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(allHovered ? Theme.Palette.ink : Theme.Palette.ink2)
                            .padding(.horizontal, 8)
                            .frame(height: 24)
                            .buttonFace(primary: false, pressed: false, cornerRadius: Theme.Radius.chip)
                    }
                    .buttonStyle(TactilePressStyle())
                    .onHover { allHovered = $0 }
                    .xdiveTooltip("Return to talking to all live agents", visibleTriggerLabel: "All")
                    .accessibilityLabel("Target all agents")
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
                    .overlay(
                        RoundedRectangle(cornerRadius: Theme.Radius.chip, style: .continuous)
                            .strokeBorder(Theme.Palette.glassBorder, lineWidth: 0.5)
                    )

                    Button(action: submitMessage) {
                        Text(sending ? "…" : (sentNotice ? "Sent" : "Send"))
                            .font(.system(size: 11.5, weight: .semibold))
                            .foregroundStyle(Theme.Palette.ink)
                            .padding(.horizontal, 10)
                            .frame(height: 28)
                            .buttonFace(primary: false, pressed: false, cornerRadius: Theme.Radius.chip)
                    }
                    .buttonStyle(TactilePressStyle())
                    .disabled(sending || messageDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    .accessibilityLabel("Send message to \(actors.count) agents")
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
        .overlay(
            RoundedRectangle(cornerRadius: Theme.Radius.chip, style: .continuous)
                .strokeBorder(Theme.Palette.glassBorder, lineWidth: 0.5)
        )
        .transition(.opacity.combined(with: .move(edge: .top)))
    }
}

// MARK: - Floating On-Screen Actor Quick Action Card (wraps FocusedActorDetailStrip)

/// Floating quick-action card anchored directly next to an on-screen actor cursor/avatar pill.
/// Pure `#FFFFFF` white in Light mode, obsidian dark in Dark mode, zero yellow/beige, zero colored borders,
/// embedding the exact shared `FocusedActorDetailStrip` so Menu Bar and Floating Cursors stay 100% unified.
public struct ActorQuickActionCard: View {
    public static let fixedWidth: CGFloat = 372

    public let actor: ActorSeen
    public var connectedNames: Set<String>
    public var installedHarnesses: [InstalledHarnessItem]
    public var loadingHarnesses: Bool
    public var inviteCopied: Bool
    @Binding public var openInPresented: Bool
    @Binding public var messageExpanded: Bool
    public var speechLevel: Double
    public var initialMessageDraft: String
    public var onLoadHarnesses: (() -> Void)?
    public var onOpenIn: ((ActorSeen, InstalledHarnessItem) -> Void)?
    public var onSendMessage: ((ActorSeen, String) async -> Bool)?
    public var onDidSendMessage: (() -> Void)?
    public var onInvite: ((ActorSeen) -> Void)?
    public var onLeave: ((ActorSeen) -> Void)?
    public var onRename: ((ActorSeen) -> Void)?
    public var onDismiss: (() -> Void)?

    @ViewState private var closeHovered: Bool = false
    @Environment(\.colorScheme) private var colorScheme

    public init(
        actor: ActorSeen,
        connectedNames: Set<String> = [],
        installedHarnesses: [InstalledHarnessItem] = [],
        loadingHarnesses: Bool = false,
        inviteCopied: Bool = false,
        openInPresented: Binding<Bool>,
        messageExpanded: Binding<Bool>,
        speechLevel: Double = 0,
        initialMessageDraft: String = "",
        onLoadHarnesses: (() -> Void)? = nil,
        onOpenIn: ((ActorSeen, InstalledHarnessItem) -> Void)? = nil,
        onSendMessage: ((ActorSeen, String) async -> Bool)? = nil,
        onDidSendMessage: (() -> Void)? = nil,
        onInvite: ((ActorSeen) -> Void)? = nil,
        onLeave: ((ActorSeen) -> Void)? = nil,
        onRename: ((ActorSeen) -> Void)? = nil,
        onDismiss: (() -> Void)? = nil
    ) {
        self.actor = actor
        self.connectedNames = connectedNames
        self.installedHarnesses = installedHarnesses
        self.loadingHarnesses = loadingHarnesses
        self.inviteCopied = inviteCopied
        self._openInPresented = openInPresented
        self._messageExpanded = messageExpanded
        self.speechLevel = speechLevel
        self.initialMessageDraft = initialMessageDraft
        self.onLoadHarnesses = onLoadHarnesses
        self.onOpenIn = onOpenIn
        self.onSendMessage = onSendMessage
        self.onDidSendMessage = onDidSendMessage
        self.onInvite = onInvite
        self.onLeave = onLeave
        self.onRename = onRename
        self.onDismiss = onDismiss
    }

    private var shortName: String { ActiveActors.shortName(for: actor.name) }
    private var resolvedProvider: String? { ActiveActors.provider(for: actor) }
    private var actorStatus: ActorAvatarStatus { ActiveActors.status(for: actor) }

    private var cardFill: Color {
        colorScheme == .dark ? Color(red: 0.09, green: 0.09, blue: 0.10) : Color.white
    }

    private var cardBorder: Color {
        colorScheme == .dark ? Color.white.opacity(0.14) : Color.black.opacity(0.11)
    }

    public var body: some View {
        let shape = RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous)
        VStack(alignment: .leading, spacing: 10) {
            // Compact actor identity header
            HStack(spacing: 9) {
                AmbientActorIdentityStack(
                    actorId: shortName,
                    size: 24,
                    status: actorStatus,
                    speechLevel: speechLevel,
                    provider: resolvedProvider
                )

                VStack(alignment: .leading, spacing: 1) {
                    Text(shortName)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(Theme.Palette.ink)
                        .lineLimit(1)
                    if let work = actor.working_on?.trimmingCharacters(in: .whitespacesAndNewlines), !work.isEmpty {
                        Text(work)
                            .font(.system(size: 11, weight: .regular))
                            .foregroundStyle(Theme.Palette.ink2)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                }

                Spacer(minLength: 6)

                if let onDismiss {
                    Button(action: onDismiss) {
                        Image(systemName: "xmark")
                            .font(.system(size: 9.5, weight: .semibold))
                            .foregroundStyle(closeHovered ? Theme.Palette.ink : Theme.Palette.ink3)
                            .frame(width: 22, height: 22)
                            .background(
                                RoundedRectangle(cornerRadius: Theme.Radius.chip, style: .continuous)
                                    .fill(closeHovered ? Theme.Palette.glassHover : Color.clear)
                            )
                            .contentShape(RoundedRectangle(cornerRadius: Theme.Radius.chip, style: .continuous))
                    }
                    .buttonStyle(TactilePressStyle())
                    .onHover { closeHovered = $0 }
                    .xdiveTooltip("Close", shortcut: "Esc")
                    .accessibilityLabel("Close \(shortName) actions")
                }
            }

            // Shared single-source-of-truth action strip (On the call / Open in ⌄ / Message / Kick or Invite)
            FocusedActorDetailStrip(
                actor: actor,
                connectedNames: connectedNames,
                installedHarnesses: installedHarnesses,
                loadingHarnesses: loadingHarnesses,
                inviteCopied: inviteCopied,
                openInPresented: $openInPresented,
                messageExpanded: $messageExpanded,
                showActorNameInRow: false,
                embeddedInCard: true,
                initialMessageDraft: initialMessageDraft,
                onLoadHarnesses: onLoadHarnesses,
                onOpenIn: onOpenIn,
                onSendMessage: onSendMessage,
                onDidSendMessage: onDidSendMessage,
                onInvite: onInvite,
                onLeave: onLeave,
                onRename: onRename
            )
        }
        .padding(12)
        .frame(width: Self.fixedWidth, alignment: .leading)
        .background {
            ZStack(alignment: .top) {
                shape.fill(cardFill)
                LinearGradient(
                    colors: [
                        Color.clear,
                        (colorScheme == .dark ? Color.white.opacity(0.16) : Color.white.opacity(0.9)),
                        Color.clear,
                    ],
                    startPoint: .leading,
                    endPoint: .trailing
                )
                .frame(height: 0.75)
                .padding(.horizontal, 14)
                .allowsHitTesting(false)
            }
            .clipShape(shape)
        }
        .overlay(shape.strokeBorder(cardBorder, lineWidth: 0.5))
        .shadow(color: Color.black.opacity(colorScheme == .dark ? 0.42 : 0.14), radius: 18, y: 8)
        .shadow(color: Color.black.opacity(colorScheme == .dark ? 0.24 : 0.06), radius: 3, y: 1)
    }
}

// MARK: - Action Handlers, Observable State & Floating Panel Controller

/// Clean callback bridge from `OverlayController` floating actor cursors/avatars to `AppState` (or tests).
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

/// Observable presentation state for the floating on-screen actor action card.
public final class FloatingActorActionState: ObservableObject {
    @Published public var actor: ActorSeen?
    @Published public var anchorRect: CGRect?
    @Published public var connectedNames: Set<String> = []
    @Published public var installedHarnesses: [InstalledHarnessItem] = []
    @Published public var loadingHarnesses: Bool = false
    @Published public var inviteCopied: Bool = false
    @Published public var openInPresented: Bool = false
    @Published public var messageExpanded: Bool = false
    @Published public var isPresented: Bool = false
    @Published public var speechLevel: Double = 0

    public init() {}

    public func reset() {
        isPresented = false
        actor = nil
        anchorRect = nil
        openInPresented = false
        messageExpanded = false
        loadingHarnesses = false
        inviteCopied = false
    }
}

/// Pure, deterministic Quartz <-> AppKit placement calculator for the floating actor action panel.
/// Places the card directly below the clicked cursor/avatar badge (or flips cleanly above near the screen bottom),
/// clamping strictly inside `visibleFrameQuartz` with `edgeMargin`.
public struct FloatingActorPopoverPlacement: Equatable {
    public static let shadowHorizontal: CGFloat = 22
    public static let shadowTop: CGFloat = 12
    public static let shadowBottom: CGFloat = 28
    public static let anchorGap: CGFloat = 8
    public static let screenEdgeMargin: CGFloat = 10

    /// Visual card frame in Quartz global coordinates (origin top-left).
    public let cardFrameQuartz: CGRect
    /// Transparent `NSPanel` frame in AppKit global screen coordinates (origin bottom-left), including shadow bleed.
    public let panelFrameAppKit: CGRect
    /// True when the card flipped above the anchor because placing below would clip the bottom edge.
    public let flippedAbove: Bool

    public static func compute(
        cardSize: CGSize,
        anchorQuartzRect: CGRect,
        visibleFrameQuartz: CGRect,
        mainDisplayHeight: CGFloat,
        edgeMargin: CGFloat = screenEdgeMargin
    ) -> FloatingActorPopoverPlacement {
        let minX = visibleFrameQuartz.minX + edgeMargin
        let maxX = visibleFrameQuartz.maxX - edgeMargin - cardSize.width
        let rawX = (anchorQuartzRect.midX - cardSize.width * 0.5).rounded()
        let clampedX = minX <= maxX ? min(max(rawX, minX), maxX) : visibleFrameQuartz.minX

        let belowY = (anchorQuartzRect.maxY + anchorGap).rounded()
        let aboveY = (anchorQuartzRect.minY - anchorGap - cardSize.height).rounded()
        let minY = visibleFrameQuartz.minY + edgeMargin
        let maxY = visibleFrameQuartz.maxY - edgeMargin - cardSize.height

        let flipped: Bool
        let chosenY: CGFloat
        if belowY <= maxY {
            flipped = false
            chosenY = max(minY, belowY)
        } else if aboveY >= minY {
            flipped = true
            chosenY = min(maxY, aboveY)
        } else {
            flipped = aboveY >= minY
            chosenY = minY <= maxY ? min(max(belowY, minY), maxY) : visibleFrameQuartz.minY
        }

        let cardQuartz = CGRect(x: clampedX, y: chosenY, width: cardSize.width, height: cardSize.height)
        let panelQuartz = CGRect(
            x: cardQuartz.minX - shadowHorizontal,
            y: cardQuartz.minY - shadowTop,
            width: cardQuartz.width + shadowHorizontal * 2,
            height: cardQuartz.height + shadowTop + shadowBottom
        )
        let panelAppKit = CGRect(
            x: panelQuartz.minX,
            y: mainDisplayHeight - panelQuartz.maxY,
            width: panelQuartz.width,
            height: panelQuartz.height
        )
        return FloatingActorPopoverPlacement(
            cardFrameQuartz: cardQuartz,
            panelFrameAppKit: panelAppKit,
            flippedAbove: flipped
        )
    }
}

/// Borderless, transparent, non-activating `NSPanel` for a clicked floating actor badge.
/// Becomes key ONLY while opened so typing in the inline `Message` box works cleanly,
/// and never captures clicks outside its compact card frame.
final class FloatingActorActionPanel: NSPanel {
    var onDismiss: (() -> Void)?

    init(contentRect: CGRect) {
        super.init(
            contentRect: contentRect,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        level = NSWindow.Level(rawValue: NSWindow.Level.screenSaver.rawValue + 1)
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        isReleasedWhenClosed = false
        hidesOnDeactivate = false
        becomesKeyOnlyIfNeeded = false
        collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
        sharingType = .readOnly
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    override func cancelOperation(_ sender: Any?) {
        onDismiss?()
    }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 { // Escape
            onDismiss?()
            return
        }
        super.keyDown(with: event)
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if flags == .command, event.charactersIgnoringModifiers?.lowercased() == "w" {
            onDismiss?()
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    override func sendEvent(_ event: NSEvent) {
        if OverlayPanel.dropsInjected(event.type, event.cgEvent) { return }
        super.sendEvent(event)
    }
}

/// Internal SwiftUI host bridging `FloatingActorActionState` into `ActorQuickActionCard` inside the padded `NSPanel`.
private struct FloatingActorActionHostView: View {
    @ObservedObject var state: FloatingActorActionState
    let onLoadHarnesses: () -> Void
    let onOpenIn: (ActorSeen, InstalledHarnessItem) -> Void
    let onSendMessage: (ActorSeen, String) async -> Bool
    let onDidSendMessage: () -> Void
    let onInvite: (ActorSeen) -> Void
    let onLeave: (ActorSeen) -> Void
    let onRename: ((ActorSeen) -> Void)?
    let onDismiss: () -> Void
    let onCardSizeChange: (CGSize) -> Void

    var body: some View {
        Group {
            if let actor = state.actor {
                ActorQuickActionCard(
                    actor: actor,
                    connectedNames: state.connectedNames,
                    installedHarnesses: state.installedHarnesses,
                    loadingHarnesses: state.loadingHarnesses,
                    inviteCopied: state.inviteCopied,
                    openInPresented: $state.openInPresented,
                    messageExpanded: $state.messageExpanded,
                    speechLevel: state.speechLevel,
                    onLoadHarnesses: onLoadHarnesses,
                    onOpenIn: onOpenIn,
                    onSendMessage: onSendMessage,
                    onDidSendMessage: onDidSendMessage,
                    onInvite: onInvite,
                    onLeave: onLeave,
                    onRename: onRename,
                    onDismiss: onDismiss
                )
                .background(GeometryReader { g in
                    Color.clear.preference(key: FloatingCardSizeKey.self, value: g.size)
                })
                .padding(.top, FloatingActorPopoverPlacement.shadowTop)
                .padding(.bottom, FloatingActorPopoverPlacement.shadowBottom)
                .padding(.horizontal, FloatingActorPopoverPlacement.shadowHorizontal)
            }
        }
        .onPreferenceChange(FloatingCardSizeKey.self) { size in
            guard size.width > 10, size.height > 10 else { return }
            onCardSizeChange(size)
        }
    }
}

private struct FloatingCardSizeKey: PreferenceKey {
    static var defaultValue: CGSize = .zero
    static func reduce(value: inout CGSize, nextValue: () -> CGSize) {
        let next = nextValue()
        if next.width > 0 && next.height > 0 { value = next }
    }
}

/// Owns the lifecycle, focus, dismissal, and placement of the floating actor action panel.
/// When closed, zero panels exist and desktop focus is completely untouched.
public final class FloatingActorActionController {
    public let state = FloatingActorActionState()
    var panel: FloatingActorActionPanel?
    private var handlers = FloatingActorActionHandlers()
    private var lastCardSize = CGSize(width: ActorQuickActionCard.fixedWidth, height: 108)
    private var monitors: [Any] = []
    private var spaceObserver: NSObjectProtocol?
    private var visibleToCapture = false
    private var loadTask: Task<Void, Never>?
    /// Optional predicate returning true when a Quartz global point lies inside an on-screen actor badge
    /// so the badge's own click handler handles toggling/switching cleanly without double-toggling.
    public var isPointInActorBadge: ((CGPoint) -> Bool)?

    public var isPresented: Bool { state.isPresented }
    public var windowNumber: Int? { panel?.isVisible == true ? panel?.windowNumber : nil }

    public init() {}

    deinit {
        removeMonitors()
    }

    public func setVisibleToCapture(_ on: Bool) {
        visibleToCapture = on
        // Always stay .readOnly so user screenshots work; AI capture is controlled via SCContentFilter.
        panel?.sharingType = .readOnly
    }

    /// Presents the floating quick-action card anchored to `anchorRect` (Quartz global points).
    /// Left-clicking the same actor while already open toggles it closed cleanly; right-clicking expands inline message.
    public func present(
        actor: ActorSeen,
        anchorRect: CGRect,
        connectedNames: Set<String> = [],
        speechLevel: Double = 0,
        expandMessage: Bool = false,
        handlers: FloatingActorActionHandlers,
        openPanelWindow: Bool = true
    ) {
        if state.isPresented, state.actor?.id == actor.id, !expandMessage {
            dismiss()
            return
        }

        self.handlers = handlers
        state.actor = actor
        state.anchorRect = anchorRect
        state.connectedNames = connectedNames
        state.speechLevel = speechLevel
        state.openInPresented = false
        state.messageExpanded = expandMessage
        state.inviteCopied = false
        state.isPresented = true

        loadHarnesses(for: actor)

        guard openPanelWindow else { return }
        showOrUpdatePanel(anchorRect: anchorRect)
    }

    /// Refreshes the displayed actor metadata in place when `actors.updated` arrives while open.
    public func syncActors(_ actors: [ActorSeen], connectedNames: Set<String>) {
        guard state.isPresented, let currentID = state.actor?.id else { return }
        state.connectedNames = connectedNames
        if let updated = actors.first(where: { $0.id == currentID }) {
            state.actor = updated
        }
    }

    /// Triggers installed-only harness discovery for the currently presented actor.
    public func loadHarnesses(for actor: ActorSeen) {
        loadTask?.cancel()
        guard let loader = handlers.onLoadHarnesses else {
            state.loadingHarnesses = false
            return
        }
        state.loadingHarnesses = true
        let actorID = actor.id
        loadTask = Task { @MainActor [weak self] in
            let items = await loader(actor)
            guard let self, !Task.isCancelled, self.state.actor?.id == actorID else { return }
            self.state.installedHarnesses = items
            self.state.loadingHarnesses = false
        }
    }

    /// Invokes `actor_open_in` for the chosen harness and dismisses the floating panel.
    public func selectHarness(_ harness: InstalledHarnessItem) {
        guard let actor = state.actor else { return }
        state.openInPresented = false
        handlers.onOpenIn?(actor, harness)
        dismiss()
    }

    /// Sends a quick inline message via `actor_steer` (non-blocking).
    public func sendMessage(_ text: String) async -> Bool {
        guard let actor = state.actor, let sender = handlers.onSendMessage else { return false }
        return await sender(actor, text)
    }

    /// Invokes the 1-click call invite flow.
    public func inviteCurrentActor() {
        guard let actor = state.actor else { return }
        handlers.onInvite?(actor)
        state.inviteCopied = true
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(1500))
            self?.state.inviteCopied = false
        }
    }

    /// Disconnects the current actor from the call and dismisses the panel.
    public func leaveCurrentActor() {
        guard let actor = state.actor else { return }
        handlers.onLeave?(actor)
        dismiss()
    }

    public func dismiss() {
        loadTask?.cancel()
        loadTask = nil
        removeMonitors()
        if let p = panel {
            p.orderOut(nil)
            OwnWindows.set(p.windowNumber, ignoresMouseEvents: true)
            panel = nil
        }
        state.reset()
    }

    private func showOrUpdatePanel(anchorRect: CGRect) {
        let screens = NSScreen.screens
        guard !screens.isEmpty else { return }

        let mainH = CGDisplayBounds(CGMainDisplayID()).height
        let targetScreen = Self.screenContaining(quartzPoint: CGPoint(x: anchorRect.midX, y: anchorRect.midY), screens: screens, mainDisplayHeight: mainH)
            ?? screens[0]
        let visibleQuartz = Self.quartzVisibleFrame(for: targetScreen, mainDisplayHeight: mainH)

        let placement = FloatingActorPopoverPlacement.compute(
            cardSize: lastCardSize,
            anchorQuartzRect: anchorRect,
            visibleFrameQuartz: visibleQuartz,
            mainDisplayHeight: mainH
        )

        if let existing = panel {
            existing.setFrame(placement.panelFrameAppKit, display: true)
            existing.makeKeyAndOrderFront(nil)
            return
        }

        let p = FloatingActorActionPanel(contentRect: placement.panelFrameAppKit)
        p.sharingType = .readOnly
        p.onDismiss = { [weak self] in self?.dismiss() }

        let hostView = FloatingActorActionHostView(
            state: state,
            onLoadHarnesses: { [weak self] in
                guard let self, let actor = self.state.actor else { return }
                self.loadHarnesses(for: actor)
            },
            onOpenIn: { [weak self] _, chosen in
                self?.selectHarness(chosen)
            },
            onSendMessage: { [weak self] _, text in
                guard let self else { return false }
                return await self.sendMessage(text)
            },
            onDidSendMessage: { [weak self] in
                self?.dismiss()
            },
            onInvite: { [weak self] _ in
                self?.inviteCurrentActor()
            },
            onLeave: { [weak self] _ in
                self?.leaveCurrentActor()
            },
            onRename: handlers.onRename.map { cb in
                { [weak self] actor in
                    self?.dismiss()
                    cb(actor)
                }
            },
            onDismiss: { [weak self] in
                self?.dismiss()
            },
            onCardSizeChange: { [weak self] newSize in
                self?.reposition(cardSize: newSize)
            }
        )
        let host = NSHostingController(rootView: hostView)
        host.sizingOptions = [.preferredContentSize]
        host.view.wantsLayer = true
        host.view.layer?.backgroundColor = NSColor.clear.cgColor
        p.contentViewController = host

        let measured = host.sizeThatFits(in: CGSize(
            width: ActorQuickActionCard.fixedWidth + FloatingActorPopoverPlacement.shadowHorizontal * 2,
            height: 400
        ))
        let cardW = ActorQuickActionCard.fixedWidth
        let cardH = max(92, measured.height - FloatingActorPopoverPlacement.shadowTop - FloatingActorPopoverPlacement.shadowBottom)
        lastCardSize = CGSize(width: cardW, height: cardH)
        let refined = FloatingActorPopoverPlacement.compute(
            cardSize: lastCardSize,
            anchorQuartzRect: anchorRect,
            visibleFrameQuartz: visibleQuartz,
            mainDisplayHeight: mainH
        )
        p.setFrame(refined.panelFrameAppKit, display: false)
        p.makeKeyAndOrderFront(nil)
        OwnWindows.set(p.windowNumber, ignoresMouseEvents: false)
        panel = p
        installDismissMonitors()
    }

    private func reposition(cardSize: CGSize) {
        guard let p = panel, let anchorRect = state.anchorRect else { return }
        if abs(cardSize.width - lastCardSize.width) < 0.5 && abs(cardSize.height - lastCardSize.height) < 0.5 {
            return
        }
        lastCardSize = cardSize
        let screens = NSScreen.screens
        guard !screens.isEmpty else { return }
        let mainH = CGDisplayBounds(CGMainDisplayID()).height
        let screen = Self.screenContaining(quartzPoint: CGPoint(x: anchorRect.midX, y: anchorRect.midY), screens: screens, mainDisplayHeight: mainH)
            ?? screens[0]
        let visibleQuartz = Self.quartzVisibleFrame(for: screen, mainDisplayHeight: mainH)
        let placement = FloatingActorPopoverPlacement.compute(
            cardSize: cardSize,
            anchorQuartzRect: anchorRect,
            visibleFrameQuartz: visibleQuartz,
            mainDisplayHeight: mainH
        )
        p.setFrame(placement.panelFrameAppKit, display: true)
    }

    private func installDismissMonitors() {
        removeMonitors()
        let mask: NSEvent.EventTypeMask = [.leftMouseDown, .rightMouseDown, .otherMouseDown]
        if let global = NSEvent.addGlobalMonitorForEvents(matching: mask, handler: { [weak self] _ in
            DispatchQueue.main.async {
                guard let self, self.isPresented else { return }
                let loc = NSEvent.mouseLocation
                if !self.isScreenPointInsidePanelOrPopover(loc) {
                    self.dismiss()
                }
            }
        }) {
            monitors.append(global)
        }
        if let local = NSEvent.addLocalMonitorForEvents(matching: mask, handler: { [weak self] event in
            guard let self, self.isPresented else { return event }
            if !self.isLocalEventInsidePanelOrPopover(event) {
                self.dismiss()
            }
            return event
        }) {
            monitors.append(local)
        }
        spaceObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.activeSpaceDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.dismiss()
        }
    }

    private func removeMonitors() {
        for m in monitors { NSEvent.removeMonitor(m) }
        monitors.removeAll()
        if let obs = spaceObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(obs)
            spaceObserver = nil
        }
    }

    private func isScreenPointInsidePanelOrPopover(_ screenPoint: NSPoint) -> Bool {
        guard let p = panel, p.isVisible else { return false }
        if p.frame.contains(screenPoint) { return true }
        if let children = p.childWindows, children.contains(where: { $0.isVisible && $0.frame.contains(screenPoint) }) {
            return true
        }
        return false
    }

    private func isLocalEventInsidePanelOrPopover(_ event: NSEvent) -> Bool {
        guard let p = panel, p.isVisible else { return false }
        if let w = event.window {
            if w === p || w.parent === p { return true }
            if let children = p.childWindows, children.contains(where: { $0 === w }) { return true }
        }
        let loc = NSEvent.mouseLocation
        if isScreenPointInsidePanelOrPopover(loc) { return true }
        if let hitBadge = isPointInActorBadge {
            let mainH = CGDisplayBounds(CGMainDisplayID()).height
            let quartzPt = CGPoint(x: loc.x, y: mainH - loc.y)
            if hitBadge(quartzPt) { return true }
        }
        return false
    }

    private static func quartzVisibleFrame(for screen: NSScreen, mainDisplayHeight: CGFloat) -> CGRect {
        let vf = screen.visibleFrame
        return CGRect(
            x: vf.minX,
            y: mainDisplayHeight - vf.maxY,
            width: vf.width,
            height: vf.height
        )
    }

    private static func screenContaining(quartzPoint: CGPoint, screens: [NSScreen], mainDisplayHeight: CGFloat) -> NSScreen? {
        let appKitPoint = CGPoint(x: quartzPoint.x, y: mainDisplayHeight - quartzPoint.y)
        return screens.first { $0.frame.contains(appKitPoint) }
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
