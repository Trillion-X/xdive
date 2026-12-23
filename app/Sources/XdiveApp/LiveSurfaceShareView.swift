import AppKit
import SwiftUI
import XdiveClient
import XdiveCore

// MARK: - Universal Actor Access Rule (Aligned with `tools/share-live-screens-and-surfaces` + `surface-policies.json`)

/// Who a custom access rule applies to: any individual (person or AI), any group/team, or anyone.
enum ShareAudienceKind: String, CaseIterable, Equatable, Sendable {
    case actor = "actor"
    case group = "group"
    case anyone = "anyone"

    var label: String {
        switch self {
        case .actor: return "Individual"
        case .group: return "Group"
        case .anyone: return "Anyone"
        }
    }
}

/// One custom access rule: every actor (person, AI, group, script) uses the exact same record shape.
/// `principal` identifies who; `scopeID`/`scopeTarget` name what they see; `capabilities` is an open
/// DATA set loaded from `sharing-grants-schema.json`; `endRuleID`/`customEndRule` map to optional end rules.
struct ActorShareGrant: Identifiable, Equatable, Sendable {
    var id: String { principal }
    var principal: String
    var displayName: String
    var audienceKind: ShareAudienceKind = .actor
    var provider: String?
    var scopeID: String
    var scopeTarget: String?
    var capabilities: Set<String>
    var endRuleID: String
    var customEndRule: String? = nil
    var joinURL: String?
}

// MARK: - Live Controller (Global Live Share + `tools/share-live-screens-and-surfaces` Universal Access Model)

@MainActor
final class LiveSurfaceShareController: ObservableObject {
    typealias Transport = (_ payload: [String: Any]) async throws -> [String: Any]
    typealias URLOpener = (_ url: URL) -> Bool

    static let customScopeID = "custom"
    static let customEndRuleID = "custom"
    static let autoRouteID = "auto"

    static let loopbackRefusalCopy = "This Mac only — connect internet relay to share remotely"
    static let globalLiveCopy = "Live • Anyone with link can join"
    static let lanOnlyCopy = "Same Wi-Fi only — teammates outside your network cannot open this link"

    let policyRegistry: SharingPolicyRegistry
    let frameProducer: LiveShareFrameProducer

    @Published var isSharing: Bool = false
    @Published var isBusy: Bool = false
    @Published var isOffline: Bool = false
    @Published var roomID: String?
    @Published var hostURL: String?
    @Published var shareLink: String?
    /// Open reachability scope (`"global"`, `"lan"`, `"loopback"`). Zero closed enum.
    @Published var reachScope: String = "global"
    /// Gate H1: hard-false when loopback or unverified; blocks default `"Copy link"`.
    @Published var allowDefaultCopyLink: Bool = true
    /// Active DATA route ID from `share-transports.json`.
    @Published var activeTransportID: String?
    /// Plain-language status shown on the default surface (zero networking jargon).
    @Published var plainReachStatus: String = LiveSurfaceShareController.globalLiveCopy
    /// Selected connection route inside the collapsed `Advanced: Connection route` disclosure (`"auto"` or DATA route ID).
    @Published var selectedRouteID: String = LiveSurfaceShareController.autoRouteID
    /// User-supplied custom self-hosted HTTPS relay URL (Free Trillion independence).
    @Published var customRelayURL: String = ""
    /// Open-DATA routes loaded from `share-transports.json` (and optionally refreshed by daemon).
    @Published var availableRoutes: [ShareTransportRouteDefinition] = []
    /// Collapsed by default so default Settings > Sharing shows zero technical route labels.
    @Published var isAdvancedRouteExpanded: Bool = false
    @Published var routeTestStatus: String?
    @Published var isStreamingMedia: Bool = false
    @Published var publishedFramesCount: Int = 0
    /// Default permissions for everyone with a link: open set of capability IDs loaded from `sharing-grants-schema.json`.
    @Published var masterCapabilities: Set<String>
    /// What you share (`entire_screen`, `display`, `window`, `layer`, or `custom`).
    @Published var selectedScopeID: String
    /// Contextual target when sharing a specific display, app, layer, or custom combination.
    @Published var selectedScopeTarget: String = ""
    /// When it ends (`never`, `1h`, `24h`, `idle_7d`, or `custom`).
    @Published var selectedEndRuleID: String
    /// Free-form custom end rule (e.g. "30 minutes", "Tomorrow 5pm", "15m idle").
    @Published var customEndRuleText: String = ""
    /// Custom per-person, per-group, or everyone rules.
    @Published var actorGrants: [ActorShareGrant] = []
    @Published var isAddingActor: Bool = false
    @Published var draftAudienceKind: ShareAudienceKind = .actor
    @Published var draftActorName: String = ""
    @Published var draftActorScopeID: String = "entire_screen"
    @Published var draftActorScopeTarget: String = ""
    @Published var draftActorEndRuleID: String = "never"
    @Published var draftActorCustomEndRule: String = ""
    @Published var copiedTargetID: String?
    @Published var joinLinkDraft: String = "" {
        didSet {
            if joinLinkDraft != oldValue && joinError != nil {
                joinError = nil
            }
        }
    }
    @Published var statusNote: String?
    @Published var joinError: String?

    func clearJoinError() {
        if joinError != nil {
            joinError = nil
        }
    }

    private weak var appState: AppState?
    private let customTransport: Transport?
    private let openURL: URLOpener
    private var activeSignalOrigin: String?
    private var activeHostToken: String?
    private var activeE2EEKey: String?
    private var activeSurfaceID: String = "surf-main-display"

    init(
        appState: AppState? = nil,
        policyRegistry: SharingPolicyRegistry = .shared,
        frameProducer: LiveShareFrameProducer = LiveShareFrameProducer(),
        transport: Transport? = nil,
        openURL: @escaping URLOpener = { NSWorkspace.shared.open($0) }
    ) {
        self.appState = appState
        self.policyRegistry = policyRegistry
        self.frameProducer = frameProducer
        self.customTransport = transport
        self.openURL = openURL
        self.masterCapabilities = policyRegistry.defaultCapabilityIDs
        self.selectedScopeID = policyRegistry.scopes.first?.id ?? "entire_screen"
        self.selectedEndRuleID = policyRegistry.endRules.first?.id ?? "never"
        self.availableRoutes = policyRegistry.transportRoutes
    }

    /// True when the active session is blocked by Gate H1 (loopback-only or `allowDefaultCopyLink == false`).
    var isLoopbackRefused: Bool {
        reachScope == "loopback" || !allowDefaultCopyLink
    }

    /// Plain-language copy button title for the active reach scope (`Copy link` for global, `Copy Wi-Fi link` for LAN).
    var copyLinkButtonTitle: String {
        if reachScope == "lan" {
            return "Copy Wi-Fi link"
        }
        return "Copy link"
    }

    var selectedRouteNeedsCustomOrigin: Bool {
        if selectedRouteID == "custom_self_hosted_relay" { return true }
        return availableRoutes.first(where: { $0.id == selectedRouteID })?.userEditableOrigin == true
    }

    func plainScopeLabel(for scopeID: String) -> String {
        switch scopeID {
        case "global": return "Global internet"
        case "lan": return "Same Wi-Fi only"
        case "loopback": return "This Mac only"
        default: return policyRegistry.reachScopeDefinition(for: scopeID).label
        }
    }

    /// Fail-closed URL host check so a loopback URL can NEVER sneak past H1 even from a legacy/mock reply.
    static func classifyLinkReachScope(_ rawURL: String?) -> String {
        guard let raw = rawURL?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty else {
            return "loopback"
        }
        let lower = raw.lowercased()
        if lower.hasPrefix("xdive-local://") { return "loopback" }
        guard let url = URL(string: raw),
              let scheme = url.scheme?.lowercased(),
              let host = url.host?.lowercased(),
              !host.isEmpty else {
            return "loopback"
        }
        let cleanHost = host.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        if cleanHost == "localhost"
            || cleanHost.hasSuffix(".localhost")
            || cleanHost == "::1"
            || cleanHost == "::"
            || cleanHost == "0.0.0.0"
            || cleanHost.hasPrefix("127.") {
            return "loopback"
        }
        if cleanHost.hasPrefix("10.")
            || cleanHost.hasPrefix("192.168.")
            || cleanHost.hasPrefix("169.254.")
            || cleanHost.hasSuffix(".local")
            || cleanHost.hasSuffix(".lan")
            || !cleanHost.contains(".") {
            return "lan"
        }
        let parts = cleanHost.split(separator: ".").compactMap { Int($0) }
        if parts.count == 4, parts[0] == 172, (16...31).contains(parts[1]) {
            return "lan"
        }
        if parts.count == 4, parts[0] == 100, (64...127).contains(parts[1]) {
            return "lan"
        }
        return scheme == "https" ? "global" : "loopback"
    }

    var availableCapabilities: [SharingCapabilityDefinition] {
        policyRegistry.capabilities
    }

    var availableScopes: [SharingScopeDefinition] {
        var list = policyRegistry.scopes
        if !list.contains(where: { $0.id == Self.customScopeID }) {
            list.append(SharingScopeDefinition(
                id: Self.customScopeID,
                surfaceKind: "custom",
                label: "Custom target",
                shortLabel: "Custom…",
                needsTarget: true
            ))
        }
        return list
    }

    var availableEndRules: [SharingEndRuleDefinition] {
        var list = policyRegistry.endRules
        if !list.contains(where: { $0.id == Self.customEndRuleID }) {
            list.append(SharingEndRuleDefinition(
                id: Self.customEndRuleID,
                label: "Custom end rule",
                shortLabel: "Custom…"
            ))
        }
        return list
    }

    var activeScopeDefinition: SharingScopeDefinition {
        availableScopes.first(where: { $0.id == selectedScopeID })
            ?? availableScopes.first
            ?? SharingScopeDefinition(id: "entire_screen", surfaceKind: "display", label: "Entire screen", shortLabel: "Screen", needsTarget: false)
    }

    var activeEndRuleDefinition: SharingEndRuleDefinition {
        availableEndRules.first(where: { $0.id == selectedEndRuleID })
            ?? availableEndRules.first
            ?? SharingEndRuleDefinition(id: "never", label: "Until stopped", shortLabel: "No end")
    }

    var defaultACLMode: String {
        policyRegistry.wireACLMode(for: masterCapabilities)
    }

    var availableDisplayNames: [String] {
        let names = NSScreen.screens.map(\.localizedName).filter { !$0.isEmpty }
        return names.isEmpty ? ["Main Display"] : names
    }

    var availableLayerTargets: [(id: String, title: String)] {
        let layers = appState?.spaceLayers.layers ?? []
        return layers.map { ($0.id, $0.title) }
    }

    func scopeTargetLabel(scopeID: String, target: String?) -> String {
        if scopeID == Self.customScopeID {
            let trimmed = target?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return trimmed.isEmpty ? "Custom" : trimmed
        }
        let scope = availableScopes.first(where: { $0.id == scopeID })
        let base = scope?.shortLabel ?? "Screen"
        guard let target, !target.isEmpty, scope?.needsTarget == true else {
            return scope?.label ?? "Entire screen"
        }
        if scopeID == "layer", let match = availableLayerTargets.first(where: { $0.id == target }) {
            return "\(base): \(match.title)"
        }
        return "\(base): \(target)"
    }

    func endRuleLabel(for endRuleID: String, customText: String? = nil) -> String {
        if endRuleID == Self.customEndRuleID {
            let trimmed = (customText ?? customEndRuleText).trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? "Custom" : trimmed
        }
        if endRuleID == "never" {
            return availableEndRules.first(where: { $0.id == "never" })?.label ?? "Until stopped"
        }
        return availableEndRules.first(where: { $0.id == endRuleID })?.shortLabel ?? "Until stopped"
    }

    private var hostActorID: String {
        let name = appState?.activeProfileName.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let slug = name
            .lowercased()
            .replacingOccurrences(of: "[^a-z0-9]+", with: "-", options: .regularExpression)
            .trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        return slug.isEmpty ? "host" : slug
    }

    private func send(_ payload: [String: Any]) async throws -> [String: Any] {
        if let customTransport {
            return try await customTransport(payload)
        }
        guard let appState else {
            throw NSError(domain: "xdive.share", code: 1, userInfo: [NSLocalizedDescriptionKey: "Not connected"])
        }
        return try await appState.controlSocketSend(appState.controlSocketPath, payload, 8.0)
    }

    // MARK: - Default & Custom Access Mutations

    func toggleMasterCapability(_ capabilityID: String) {
        if masterCapabilities.contains(capabilityID) {
            masterCapabilities.remove(capabilityID)
        } else {
            masterCapabilities.insert(capabilityID)
        }
    }

    func toggleActorCapability(_ capabilityID: String, for principal: String) async {
        guard let idx = actorGrants.firstIndex(where: { $0.principal == principal }) else { return }
        if actorGrants[idx].capabilities.contains(capabilityID) {
            actorGrants[idx].capabilities.remove(capabilityID)
        } else {
            actorGrants[idx].capabilities.insert(capabilityID)
        }
        let updated = actorGrants[idx]
        await syncRuleToBackend(updated)
    }

    @discardableResult
    func addActorGrant(
        name rawName: String,
        audienceKind: ShareAudienceKind = .actor,
        scopeID: String? = nil,
        scopeTarget: String? = nil,
        endRuleID: String? = nil,
        customEndRule: String? = nil,
        capabilities: Set<String>? = nil
    ) async -> ActorShareGrant? {
        let cleaned = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        let display: String
        if audienceKind == .anyone {
            display = cleaned.isEmpty ? "Anyone" : cleaned
        } else {
            guard !cleaned.isEmpty else { return nil }
            display = cleaned
        }
        let slug = display
            .lowercased()
            .replacingOccurrences(of: "[^a-z0-9]+", with: "-", options: .regularExpression)
            .trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        let prefix = audienceKind == .group ? "group" : (audienceKind == .anyone ? "anyone" : "actor")
        let principal = "\(prefix):\(slug.isEmpty ? UUID().uuidString.prefix(6).lowercased() : slug)"
        let resolvedScope = scopeID ?? selectedScopeID
        let resolvedTarget = (scopeTarget?.isEmpty == false) ? scopeTarget : (selectedScopeTarget.isEmpty ? nil : selectedScopeTarget)
        let resolvedEndRule = endRuleID ?? selectedEndRuleID
        let resolvedCustomEnd = (customEndRule?.isEmpty == false) ? customEndRule : (resolvedEndRule == Self.customEndRuleID ? customEndRuleText : nil)
        let resolvedCaps = capabilities ?? masterCapabilities

        var rule = ActorShareGrant(
            principal: principal,
            displayName: display,
            audienceKind: audienceKind,
            provider: nil,
            scopeID: resolvedScope,
            scopeTarget: resolvedTarget,
            capabilities: resolvedCaps,
            endRuleID: resolvedEndRule,
            customEndRule: resolvedCustomEnd,
            joinURL: nil
        )

        if isSharing {
            if let syncedURL = await syncRuleToBackend(rule) {
                rule.joinURL = syncedURL
            }
        }

        actorGrants.removeAll { $0.principal == rule.principal }
        actorGrants.append(rule)
        draftActorName = ""
        draftActorScopeTarget = ""
        draftActorCustomEndRule = ""
        isAddingActor = false
        statusNote = "Added access for \(display)."
        return rule
    }

    /// Instant revocation (`tools/share-live-screens-and-surfaces` + `space_layer_revoke`).
    func stopActorGrant(_ principal: String) async {
        let removedName = actorGrants.first(where: { $0.principal == principal })?.displayName
        actorGrants.removeAll { $0.principal == principal }
        let spaceID = appState?.spaceLayers.spaceID ?? "space:workspace"
        _ = try? await send([
            "op": "space_layer_revoke",
            "space_id": spaceID,
            "actor_id": principal,
        ])
        if let removedName {
            statusNote = "Stopped access for \(removedName)."
        }
    }

    @discardableResult
    private func syncRuleToBackend(_ rule: ActorShareGrant) async -> String? {
        let aclMode = policyRegistry.wireACLMode(for: rule.capabilities)
        let spaceID = appState?.spaceLayers.spaceID ?? "space:workspace"
        let layerRole = (aclMode == "view") ? "read-only" : "member"
        let endRule = availableEndRules.first(where: { $0.id == rule.endRuleID })

        var layerPayload: [String: Any] = [
            "op": "space_layer_grant",
            "space_id": spaceID,
            "actor_id": rule.principal,
            "role": layerRole,
            "actor_kind": rule.audienceKind.rawValue,
            "held_access": Array(rule.capabilities).sorted(),
        ]
        if let ttl = endRule?.ttlSeconds {
            layerPayload["expires_at"] = Date().timeIntervalSince1970 + Double(ttl)
        } else if let customEnd = rule.customEndRule, !customEnd.isEmpty {
            layerPayload["custom_end_rule"] = customEnd
        }
        _ = try? await send(layerPayload)

        guard isSharing else { return rule.joinURL }
        var joinPayload: [String: Any] = [
            "op": "surface_join",
            "actor_id": rule.principal,
            "actor_kind": rule.audienceKind.rawValue,
            "acl_mode": aclMode,
        ]
        if let target = rule.scopeTarget, !target.isEmpty {
            joinPayload["allowed_surfaces"] = [target]
        }
        if let ttl = endRule?.ttlSeconds {
            joinPayload["ttl_seconds"] = ttl
        } else if let customEnd = rule.customEndRule, !customEnd.isEmpty {
            joinPayload["custom_end_rule"] = customEnd
        }
        guard let reply = try? await send(joinPayload),
              let url = reply["join_url"] as? String, !url.isEmpty else {
            return rule.joinURL
        }
        if let idx = actorGrants.firstIndex(where: { $0.principal == rule.principal }) {
            actorGrants[idx].joinURL = url
        }
        return url
    }

    // MARK: - Room Lifecycle RPCs (`surface_list`, `surface_routes`, `surface_share`, `surface_stop`)

    func refresh(forceProbe: Bool = false) async {
        do {
            var payload: [String: Any] = ["op": "surface_list"]
            if forceProbe {
                payload["force_probe"] = true
            }
            if selectedRouteID != Self.autoRouteID {
                payload["preferred_route_id"] = selectedRouteID
            }
            let trimmedCustom = customRelayURL.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmedCustom.isEmpty {
                payload["custom_origin"] = trimmedCustom
            }
            let reply = try await send(payload)
            isOffline = false
            applyListState(reply)
        } catch {
            isOffline = true
        }
    }

    /// Ensures a live room invite link is available with minimal latency:
    /// reuses any already-active daemon room first (`surface_list`), and only
    /// starts a new shared room (`surface_share`) when none is active.
    @discardableResult
    func ensureShareLink() async -> Bool {
        if isSharing, let link = shareLink, !link.isEmpty {
            return true
        }
        guard !isBusy else { return isSharing }
        await refresh()
        if isSharing, let link = shareLink, !link.isEmpty {
            return true
        }
        return await startSharing()
    }

    @discardableResult
    func startSharing(forceProbe: Bool = false) async -> Bool {
        guard !isBusy else { return false }
        isBusy = true
        statusNote = nil
        defer { isBusy = false }

        let aclMode = defaultACLMode
        let surfaceSpec = Self.surfaceSpec(
            scope: activeScopeDefinition,
            target: selectedScopeTarget.isEmpty ? nil : selectedScopeTarget,
            aclMode: aclMode
        )
        activeSurfaceID = (surfaceSpec["surface_id"] as? String) ?? "surf-main-display"

        var payload: [String: Any] = [
            "op": "surface_share",
            "host_actor": hostActorID,
            "peer_actor": "link",
            "peer_acl": aclMode,
            "surfaces": [surfaceSpec],
        ]
        if forceProbe {
            payload["force_probe"] = true
        }
        if selectedRouteID != Self.autoRouteID {
            payload["preferred_route_id"] = selectedRouteID
        }
        let trimmedCustom = customRelayURL.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedCustom.isEmpty {
            payload["custom_origin"] = trimmedCustom
        }
        if selectedEndRuleID == Self.customEndRuleID,
           !customEndRuleText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            payload["custom_end_rule"] = customEndRuleText.trimmingCharacters(in: .whitespacesAndNewlines)
        }

        do {
            let reply = try await send(payload)
            isOffline = false
            applyShareReply(reply)
            if isSharing {
                statusNote = isLoopbackRefused ? Self.loopbackRefusalCopy : plainReachStatus
            }
            let grantsToSync = actorGrants
            Task { @MainActor [weak self] in
                guard let self else { return }
                for rule in grantsToSync {
                    _ = await self.syncRuleToBackend(rule)
                }
                await self.startMediaProducerIfReady()
            }
            return isSharing
        } catch {
            isOffline = true
            statusNote = "Could not start sharing. Make sure xdive is connected."
            return false
        }
    }

    /// Re-runs the Decide-Once reachability ladder to upgrade from loopback refusal to an internet relay.
    @discardableResult
    func retryConnection() async -> Bool {
        if isSharing {
            return await startSharing(forceProbe: true)
        }
        await refresh(forceProbe: true)
        return !isLoopbackRefused
    }

    /// Probes the selected connection route inside the collapsed Advanced disclosure.
    func testSelectedRoute() async {
        routeTestStatus = "Checking…"
        var payload: [String: Any] = [
            "op": "surface_routes",
            "force_probe": true,
        ]
        if selectedRouteID != Self.autoRouteID {
            payload["preferred_route_id"] = selectedRouteID
        }
        let trimmedCustom = customRelayURL.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedCustom.isEmpty {
            payload["custom_origin"] = trimmedCustom
        }
        do {
            let reply = try await send(payload)
            updateAvailableRoutes(from: reply)
            let scope = (reply["reach_scope"] as? String) ?? "loopback"
            let allowCopy = (reply["allow_default_copy_link"] as? Bool) ?? (scope != "loopback")
            if scope == "global" && allowCopy {
                routeTestStatus = "Reachable · Global internet"
            } else if scope == "lan" {
                routeTestStatus = "Reachable · Same Wi-Fi only"
            } else {
                routeTestStatus = "Unavailable · This Mac only"
            }
        } catch {
            routeTestStatus = "Unavailable"
        }
    }

    @discardableResult
    func stopSharing() async -> Bool {
        guard !isBusy else { return false }
        isBusy = true
        defer { isBusy = false }

        // Immediately halt live ScreenCaptureKit / fallback capture and wipe E2EE key in memory (<5 ms)
        frameProducer.stop()
        isStreamingMedia = false
        publishedFramesCount = 0
        activeSignalOrigin = nil
        activeHostToken = nil
        activeE2EEKey = nil

        do {
            _ = try await send(["op": "surface_stop"])
            isSharing = false
            roomID = nil
            hostURL = nil
            shareLink = nil
            reachScope = "global"
            allowDefaultCopyLink = true
            activeTransportID = nil
            plainReachStatus = Self.globalLiveCopy
            for idx in actorGrants.indices {
                actorGrants[idx].joinURL = nil
            }
            copiedTargetID = nil
            statusNote = "Sharing stopped."
            return true
        } catch {
            statusNote = "Could not stop sharing."
            return false
        }
    }

    private func startMediaProducerIfReady() async {
        guard isSharing,
              let roomID, !roomID.isEmpty,
              let originStr = activeSignalOrigin,
              let signalOrigin = URL(string: originStr),
              let scheme = signalOrigin.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let hostToken = activeHostToken, !hostToken.isEmpty else {
            frameProducer.stop()
            isStreamingMedia = false
            return
        }
        let rootKey = (activeE2EEKey?.isEmpty == false) ? activeE2EEKey! : LiveShareE2EECrypto.generateRootKey()
        let target = LiveShareFrameProducer.PublishTarget(
            signalOrigin: signalOrigin,
            roomID: roomID,
            surfaceID: activeSurfaceID,
            actorID: hostActorID,
            hostToken: hostToken,
            e2eeRootKey: rootKey,
            scopeID: selectedScopeID,
            scopeTarget: selectedScopeTarget.isEmpty ? nil : selectedScopeTarget
        )
        let started = await frameProducer.start(target: target) { [weak self] count in
            Task { @MainActor [weak self] in
                self?.publishedFramesCount = count
            }
        }
        isStreamingMedia = started
    }

    /// Gate H1: Refuses copying a loopback link through the default `"Copy link"` path.
    @discardableResult
    func copyLink(_ link: String?, targetID: String = "default", allowLoopbackOptIn: Bool = false) -> Bool {
        if targetID == "default" && isLoopbackRefused && !allowLoopbackOptIn {
            statusNote = Self.loopbackRefusalCopy
            return false
        }
        guard let link, !link.isEmpty else { return false }
        if !allowLoopbackOptIn && Self.classifyLinkReachScope(link) == "loopback" {
            statusNote = Self.loopbackRefusalCopy
            return false
        }
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(link, forType: .string)
        copiedTargetID = targetID
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(1800))
            if copiedTargetID == targetID {
                copiedTargetID = nil
            }
        }
        return true
    }

    @discardableResult
    func joinSharedScreen() -> Bool {
        let trimmed = joinLinkDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            joinError = "Paste a share link first."
            return false
        }
        guard let url = Self.validatedShareURL(from: trimmed) else {
            joinError = "That doesn't look like a valid share link."
            return false
        }
        joinError = nil
        let opened = openURL(url)
        if opened {
            statusNote = "Opened shared screen in your browser."
        } else {
            joinError = "Could not open that link."
        }
        return opened
    }

    static func validatedShareURL(from raw: String) -> URL? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmed),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = url.host,
              !host.isEmpty else {
            return nil
        }
        return url
    }

    private func updateAvailableRoutes(from reply: [String: Any]) {
        guard let rawList = reply["available_routes"] as? [[String: Any]], !rawList.isEmpty else {
            return
        }
        let parsed: [ShareTransportRouteDefinition] = rawList.compactMap { row in
            guard let id = row["id"] as? String, !id.isEmpty else { return nil }
            let existing = policyRegistry.transportRoutes.first(where: { $0.id == id })
            return ShareTransportRouteDefinition(
                id: id,
                priority: (row["priority"] as? NSNumber)?.intValue ?? existing?.priority ?? 999,
                enabled: true,
                defaultVisible: (row["default_visible"] as? Bool) ?? existing?.defaultVisible ?? false,
                userEditableOrigin: (row["user_editable_origin"] as? Bool) ?? existing?.userEditableOrigin ?? false,
                reachScope: (row["effective_reach_scope"] as? String)
                    ?? (row["configured_reach_scope"] as? String)
                    ?? existing?.reachScope
                    ?? "global",
                kind: (row["kind"] as? String) ?? existing?.kind ?? "custom",
                origin: (row["origin"] as? String) ?? existing?.origin,
                originEnv: existing?.originEnv,
                iceProfile: existing?.iceProfile,
                label: (row["label"] as? String) ?? existing?.label ?? id,
                description: (row["description"] as? String) ?? existing?.description ?? ""
            )
        }
        if !parsed.isEmpty {
            availableRoutes = parsed.sorted { $0.priority < $1.priority }
        }
    }

    private func applyReachabilityFields(from reply: [String: Any], resolvedLink: String?) {
        updateAvailableRoutes(from: reply)
        activeTransportID = (reply["transport_id"] as? String) ?? (reply["route_id"] as? String)

        let declaredScope = (reply["reach_scope"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let classifiedScope = Self.classifyLinkReachScope(resolvedLink)

        // Fail-closed: if the link itself is loopback, NEVER upgrade to global/lan
        let effectiveScope: String
        if let declaredScope, !declaredScope.isEmpty {
            if declaredScope == "loopback" || (resolvedLink != nil && classifiedScope == "loopback") {
                effectiveScope = "loopback"
            } else {
                effectiveScope = declaredScope
            }
        } else {
            effectiveScope = classifiedScope
        }

        let declaredAllowCopy = reply["allow_default_copy_link"] as? Bool
        let effectiveAllowCopy: Bool
        if effectiveScope == "loopback" {
            effectiveAllowCopy = false
        } else {
            effectiveAllowCopy = declaredAllowCopy ?? (effectiveScope != "loopback")
        }

        reachScope = effectiveScope
        allowDefaultCopyLink = effectiveAllowCopy
        if effectiveScope == "loopback" || !effectiveAllowCopy {
            plainReachStatus = Self.loopbackRefusalCopy
        } else if effectiveScope == "lan" {
            plainReachStatus = (reply["plain_status"] as? String) ?? Self.lanOnlyCopy
        } else {
            plainReachStatus = Self.globalLiveCopy
        }
    }

    private func applyShareReply(_ reply: [String: Any]) {
        roomID = reply["room_id"] as? String
        hostURL = reply["host_url"] as? String
        activeSignalOrigin = (reply["signal_url"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        activeHostToken = reply["host_token"] as? String
        activeE2EEKey = reply["e2ee_key"] as? String
        if let surfaces = reply["surfaces"] as? [[String: Any]],
           let firstID = surfaces.first?["surface_id"] as? String, !firstID.isEmpty {
            activeSurfaceID = firstID
        }

        let rawInvites = reply["invites"] as? [String: Any] ?? [:]
        let resolvedLink: String?
        if let pubURL = reply["public_url"] as? String, !pubURL.isEmpty {
            resolvedLink = pubURL
        } else if let linkEntry = rawInvites["link"] as? [String: Any],
                  let url = linkEntry["join_url"] as? String, !url.isEmpty {
            resolvedLink = url
        } else if let first = rawInvites.values.compactMap({ ($0 as? [String: Any])?["join_url"] as? String }).first,
                  !first.isEmpty {
            resolvedLink = first
        } else {
            resolvedLink = hostURL
        }
        shareLink = resolvedLink
        applyReachabilityFields(from: reply, resolvedLink: resolvedLink)
        isSharing = (roomID != nil && !(roomID?.isEmpty ?? true))
    }

    private func applyListState(_ reply: [String: Any]) {
        let active = (reply["active"] as? Bool) ?? false
        isSharing = active
        if active {
            roomID = reply["room_id"] as? String
            hostURL = reply["host_url"] as? String
            activeSignalOrigin = (reply["signal_url"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            activeHostToken = reply["host_token"] as? String
            activeE2EEKey = reply["e2ee_key"] as? String
            let rawInvites = reply["invites"] as? [String: Any] ?? [:]
            let resolvedLink: String?
            if let pubURL = reply["public_url"] as? String, !pubURL.isEmpty {
                resolvedLink = pubURL
            } else if let linkEntry = rawInvites["link"] as? [String: Any],
                      let url = linkEntry["join_url"] as? String, !url.isEmpty {
                resolvedLink = url
            } else if let first = rawInvites.values.compactMap({ ($0 as? [String: Any])?["join_url"] as? String }).first,
                      !first.isEmpty {
                resolvedLink = first
            } else {
                resolvedLink = hostURL
            }
            shareLink = resolvedLink
            applyReachabilityFields(from: reply, resolvedLink: resolvedLink)
            for (principal, raw) in rawInvites where principal != "link" {
                guard let entry = raw as? [String: Any],
                      let url = entry["join_url"] as? String else { continue }
                let acl = (entry["acl_mode"] as? String) ?? "draw"
                if let idx = actorGrants.firstIndex(where: { $0.principal == principal }) {
                    actorGrants[idx].joinURL = url
                } else {
                    let cleanName = principal.split(separator: ":").last.map(String.init)?.capitalized ?? principal
                    actorGrants.append(ActorShareGrant(
                        principal: principal,
                        displayName: cleanName.isEmpty ? principal : cleanName,
                        provider: nil,
                        scopeID: selectedScopeID,
                        scopeTarget: selectedScopeTarget.isEmpty ? nil : selectedScopeTarget,
                        capabilities: policyRegistry.capabilityIDs(forACLMode: acl),
                        endRuleID: selectedEndRuleID,
                        joinURL: url
                    ))
                }
            }
        } else {
            roomID = nil
            hostURL = nil
            shareLink = nil
            updateAvailableRoutes(from: reply)
        }
    }

    private static func surfaceSpec(
        scope: SharingScopeDefinition,
        target: String?,
        aclMode: String
    ) -> [String: Any] {
        let screen = NSScreen.main ?? NSScreen.screens.first
        let frame = screen?.frame ?? CGRect(x: 0, y: 0, width: 1440, height: 900)
        let scale = screen?.backingScaleFactor ?? 2.0
        let widthPt = Int(frame.width.rounded())
        let heightPt = Int(frame.height.rounded())
        let title = target ?? screen?.localizedName ?? "Main Display"
        let surfaceID = target.map { "surf-\($0.lowercased().replacingOccurrences(of: "[^a-z0-9]+", with: "-", options: .regularExpression))" } ?? "surf-main-display"
        return [
            "surface_id": surfaceID,
            "kind": scope.surfaceKind,
            "title": title,
            "width": widthPt,
            "height": heightPt,
            "acl_mode": aclMode,
            "bounds": [
                "origin_x": Int(frame.origin.x.rounded()),
                "origin_y": Int(frame.origin.y.rounded()),
                "width_pt": widthPt,
                "height_pt": heightPt,
                "backing_scale": scale,
                "stream_w": widthPt,
                "stream_h": heightPt,
            ],
        ]
    }

    static func previewSample(active: Bool = true) -> LiveSurfaceShareController {
        let ctrl = LiveSurfaceShareController()
        ctrl.isSharing = active
        ctrl.reachScope = "global"
        ctrl.allowDefaultCopyLink = true
        ctrl.plainReachStatus = Self.globalLiveCopy
        ctrl.activeTransportID = "managed_goxdive_rendezvous"
        ctrl.selectedScopeID = "entire_screen"
        ctrl.selectedEndRuleID = "never"
        ctrl.masterCapabilities = ["can_view_stream", "can_draw_own_layer", "can_place_items", "can_send_cursor"]
        ctrl.actorGrants = [
            ActorShareGrant(
                principal: "actor:maya",
                displayName: "Maya",
                audienceKind: .actor,
                provider: nil,
                scopeID: "entire_screen",
                scopeTarget: nil,
                capabilities: ["can_view_stream", "can_draw_own_layer", "can_send_cursor", "can_use_voice"],
                endRuleID: "24h",
                joinURL: active ? "https://join.goxdive.com/r/room-4821-live#t=maya-cap&k=preview-e2ee-key" : nil
            ),
            ActorShareGrant(
                principal: "group:design-team",
                displayName: "Design team",
                audienceKind: .group,
                provider: nil,
                scopeID: "layer",
                scopeTarget: "Design review notes",
                capabilities: ["can_view_stream", "can_draw_own_layer", "can_place_items", "can_send_cursor"],
                endRuleID: "never",
                joinURL: active ? "https://join.goxdive.com/r/room-4821-live#t=design-cap&k=preview-e2ee-key" : nil
            ),
            ActorShareGrant(
                principal: "actor:ada",
                displayName: "Ada",
                audienceKind: .actor,
                provider: "anthropic",
                scopeID: "layer",
                scopeTarget: "Design review notes",
                capabilities: ["can_view_stream", "can_draw_own_layer", "can_place_items", "can_send_cursor"],
                endRuleID: "never",
                joinURL: active ? "https://join.goxdive.com/r/room-4821-live#t=ada-cap&k=preview-e2ee-key" : nil
            ),
        ]
        if active {
            ctrl.roomID = "room-4821-live"
            ctrl.hostURL = "https://join.goxdive.com/r/room-4821-live#t=host-cap&k=preview-e2ee-key&m=host"
            ctrl.shareLink = "https://join.goxdive.com/r/room-4821-live#t=default-cap&k=preview-e2ee-key"
        }
        return ctrl
    }

    static func previewLoopbackRefusalSample() -> LiveSurfaceShareController {
        let ctrl = previewSample(active: true)
        ctrl.reachScope = "loopback"
        ctrl.allowDefaultCopyLink = false
        ctrl.activeTransportID = "loopback_this_mac_only"
        ctrl.plainReachStatus = Self.loopbackRefusalCopy
        ctrl.shareLink = nil
        return ctrl
    }
}

// MARK: - Plain-Language Help Tooltips (`?` popovers — zero bulky subtext walls)

private enum LiveShareHelp {
    static let liveShare = SettingHelpContent(
        id: "sharing.live-share",
        title: "Live share",
        summary: "Creates a live link so anyone with the link can view or collaborate on your chosen screen, display, app, layer, or custom target. Add custom rules below to limit access to specific people, AIs, or groups."
    )
    static let whatYouShare = SettingHelpContent(
        id: "sharing.what-you-share",
        title: "What you share",
        summary: "Pick your whole screen, one display, one app, one layer, or choose Custom… to name any target or combination."
    )
    static let whenItEnds = SettingHelpContent(
        id: "sharing.when-it-ends",
        title: "When it ends",
        summary: "Choose when this share link expires. \"No end\" keeps the link open until you click Stop; or pick a time limit, idle window, or custom rule."
    )
    static let everyoneWithLink = SettingHelpContent(
        id: "sharing.everyone-with-link",
        title: "Everyone with a link",
        summary: "Default permissions for anyone who joins with your share link, unless they have a custom access rule below."
    )
    static let customAccess = SettingHelpContent(
        id: "sharing.custom-access",
        title: "Custom access",
        summary: "Give any person, AI, group, team, or everyone their own exact permissions, target, and end rule. Stop any rule anytime."
    )
    static let joinShared = SettingHelpContent(
        id: "sharing.join-shared",
        title: "Join a shared screen",
        summary: "Paste any live share link to open that shared screen in your default browser."
    )
}

// MARK: - Settings Pane View (Settings > Sharing)

struct LiveSurfaceShareView: View {
    @ObservedObject var state: AppState
    @ObservedObject var controller: LiveSurfaceShareController
    var onCompactTitleChange: ((Bool) -> Void)? = nil
    var staticSnapshot: Bool = false
    @Environment(\.colorScheme) private var colorScheme

    init(
        state: AppState,
        controller: LiveSurfaceShareController? = nil,
        onCompactTitleChange: ((Bool) -> Void)? = nil,
        staticSnapshot: Bool = false
    ) {
        self.state = state
        self.controller = controller ?? state.surfaceShare
        self.onCompactTitleChange = onCompactTitleChange
        self.staticSnapshot = staticSnapshot
    }

    var body: some View {
        Group {
            if staticSnapshot {
                VStack(alignment: .leading, spacing: SettingsMetrics.sectionSpacing) {
                    SettingsPaneHeroHeader(pane: .sharing)
                    sectionsContent
                }
                .padding(.horizontal, SettingsMetrics.contentHorizontalPadding)
                .padding(.top, 8)
                .padding(.bottom, 24)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            } else {
                SettingsPaneScroll(pane: .sharing, onCompactTitleChange: onCompactTitleChange) {
                    sectionsContent
                }
            }
        }
        .task {
            if !staticSnapshot && !controller.isSharing && !controller.isOffline {
                await controller.refresh()
            }
            if !staticSnapshot {
                _ = await state.refreshDeviceAttention()
            }
        }
        .onDisappear {
            controller.clearJoinError()
        }
    }

    @State private var showQRPopover = false

    @ViewBuilder
    private var sectionsContent: some View {
        shareYourScreenSection
        everyoneWithLinkSection
        customAccessSection
        crossDeviceContinuitySection
        joinSharedScreenSection
        advancedConnectionRouteSection
    }

    // MARK: - Section 1: Share + What you share + When it ends (Presets + Custom…)

    private var shareYourScreenSection: some View {
        SettingsSection(title: "Share") {
            SettingsRow(title: "Live share", help: LiveShareHelp.liveShare) {
                if controller.isSharing {
                    HStack(spacing: 8) {
                        if controller.isLoopbackRefused {
                            // Gate H1: Hard Loopback Refusal — disable/replace default "Copy link"
                            Button {
                                Task { await controller.retryConnection() }
                            } label: {
                                HStack(spacing: 5) {
                                    if controller.isBusy {
                                        ProgressView().controlSize(.mini)
                                    } else {
                                        Image(systemName: "arrow.clockwise")
                                            .font(.system(size: 10.5, weight: .semibold))
                                    }
                                    Text("Retry connection")
                                }
                            }
                            .buttonStyle(SecondaryButton())
                            .fixedSize()
                            .disabled(controller.isBusy)
                            .accessibilityLabel("Retry connection")
                        } else {
                            Button {
                                controller.copyLink(controller.shareLink, targetID: "default")
                            } label: {
                                HStack(spacing: 5) {
                                    Image(systemName: controller.copiedTargetID == "default" ? "checkmark" : "doc.on.doc")
                                        .font(.system(size: 10.5, weight: .semibold))
                                    Text(controller.copiedTargetID == "default" ? "Copied" : controller.copyLinkButtonTitle)
                                }
                            }
                            .buttonStyle(SecondaryButton())
                            .fixedSize()
                            .accessibilityLabel("Copy share link")

                            Button {
                                showQRPopover.toggle()
                            } label: {
                                HStack(spacing: 4) {
                                    Image(systemName: "qrcode")
                                        .font(.system(size: 10.5, weight: .semibold))
                                    Text("QR")
                                }
                            }
                            .buttonStyle(SecondaryButton())
                            .fixedSize()
                            .accessibilityLabel("Show phone join QR code")
                            .popover(isPresented: $showQRPopover, arrowEdge: .bottom) {
                                ShareQRCodePopoverContent(link: controller.shareLink ?? "")
                            }
                        }

                        Button("Stop") {
                            Task { await controller.stopSharing() }
                        }
                        .buttonStyle(SecondaryButton())
                        .fixedSize()
                        .disabled(controller.isBusy)
                        .accessibilityLabel("Stop sharing")
                    }
                } else {
                    Button {
                        Task { await controller.startSharing() }
                    } label: {
                        HStack(spacing: 5) {
                            if controller.isBusy {
                                ProgressView().controlSize(.mini)
                            } else {
                                Image(systemName: "rectangle.on.rectangle")
                                    .font(.system(size: 11, weight: .medium))
                            }
                            Text("Start sharing")
                        }
                    }
                    .buttonStyle(SecondaryButton())
                    .fixedSize()
                    .disabled(controller.isBusy)
                    .accessibilityLabel("Start sharing")
                }
            }

            if controller.isSharing {
                liveReachStatusBanner
            }

            SettingsRow(title: "What you share", help: LiveShareHelp.whatYouShare) {
                SettingsSegmentedControl(
                    selection: $controller.selectedScopeID,
                    options: controller.availableScopes.map { ($0.id, $0.shortLabel) },
                    accessibilityLabel: "What you share"
                )
                .frame(width: 316)
            }

            if controller.activeScopeDefinition.needsTarget {
                targetPickerRow
            }

            SettingsRow(title: "When it ends", help: LiveShareHelp.whenItEnds) {
                SettingsSegmentedControl(
                    selection: $controller.selectedEndRuleID,
                    options: controller.availableEndRules.map {
                        ($0.id, $0.shortLabel)
                    },
                    accessibilityLabel: "When it ends"
                )
                .frame(width: 316)
            }

            if controller.selectedEndRuleID == LiveSurfaceShareController.customEndRuleID {
                customEndRuleRow
            }
        }
    }

    private var targetPickerRow: some View {
        let isDark = colorScheme == .dark
        let scope = controller.activeScopeDefinition
        return SettingsRow(title: scope.label) {
            if scope.id == LiveSurfaceShareController.customScopeID {
                styledInputField(
                    placeholder: "e.g. Safari + Notes, Display 2",
                    text: $controller.selectedScopeTarget,
                    isDark: isDark
                )
                .frame(width: 240)
            } else if scope.id == "display" {
                Picker("", selection: $controller.selectedScopeTarget) {
                    ForEach(controller.availableDisplayNames, id: \.self) { name in
                        Text(name).tag(name)
                    }
                }
                .labelsHidden()
                .frame(width: 216)
            } else if scope.id == "layer" {
                Picker("", selection: $controller.selectedScopeTarget) {
                    Text("All active layers").tag("")
                    ForEach(controller.availableLayerTargets, id: \.id) { layer in
                        Text(layer.title).tag(layer.id)
                    }
                }
                .labelsHidden()
                .frame(width: 216)
            } else {
                Picker("", selection: $controller.selectedScopeTarget) {
                    Text("Pick an app").tag("")
                    ForEach(SettingsView.appChoices(controller.selectedScopeTarget), id: \.self) { app in
                        Text(app).tag(app)
                    }
                }
                .labelsHidden()
                .frame(width: 216)
            }
        }
    }

    private var customEndRuleRow: some View {
        let isDark = colorScheme == .dark
        return SettingsRow(title: "Custom end rule") {
            styledInputField(
                placeholder: "e.g. 30 minutes, tomorrow 5pm",
                text: $controller.customEndRuleText,
                isDark: isDark
            )
            .frame(width: 240)
        }
    }

    // MARK: - Section 2: Everyone with a link (Default Permissions)

    private var everyoneWithLinkSection: some View {
        let columns = [
            GridItem(.flexible(), spacing: 8),
            GridItem(.flexible(), spacing: 8),
        ]

        return SettingsSection(title: "Everyone with a link") {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 5) {
                    Text("Default permissions")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(P.ink)
                    SettingHelpButton(LiveShareHelp.everyoneWithLink)
                    Spacer(minLength: 0)
                }

                LazyVGrid(columns: columns, alignment: .leading, spacing: 8) {
                    ForEach(controller.availableCapabilities) { cap in
                        let enabled = controller.masterCapabilities.contains(cap.id)
                        CapabilityToggleCell(
                            capability: cap,
                            enabled: enabled
                        ) {
                            controller.toggleMasterCapability(cap.id)
                        }
                    }
                }
            }
            .padding(.horizontal, SettingsMetrics.rowHorizontalPadding)
            .padding(.vertical, 12)
        }
    }

    // MARK: - Section 3: Custom access (Who can join — Person/AI, Group, or Anyone)

    private var customAccessSection: some View {
        SettingsSection(title: "Custom access") {
            SettingsRow(title: "Who can join", help: LiveShareHelp.customAccess) {
                Button {
                    withAnimation(Theme.Motion.snappy) {
                        controller.isAddingActor.toggle()
                    }
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "plus")
                            .font(.system(size: 10.5, weight: .semibold))
                        Text("Add access")
                    }
                }
                .buttonStyle(SecondaryButton())
                .fixedSize()
                .accessibilityLabel("Add custom access")
            }

            if controller.isAddingActor {
                addActorFormRow
            }

            if controller.actorGrants.isEmpty {
                HStack(spacing: 10) {
                    SettingsSidebarIconTile(symbol: "person.2", selected: false, size: 28)
                    Text("Everyone with a link uses the default permissions above.")
                        .font(T.callout)
                        .foregroundStyle(P.ink2)
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, SettingsMetrics.rowHorizontalPadding)
                .padding(.vertical, 14)
            } else {
                ForEach(controller.actorGrants) { rule in
                    ActorAccessRuleRow(
                        rule: rule,
                        capabilities: controller.availableCapabilities,
                        targetLabel: controller.scopeTargetLabel(scopeID: rule.scopeID, target: rule.scopeTarget),
                        endLabel: controller.endRuleLabel(for: rule.endRuleID, customText: rule.customEndRule),
                        copied: controller.copiedTargetID == rule.principal,
                        allowCopy: !controller.isLoopbackRefused,
                        onToggleCapability: { capID in
                            Task { await controller.toggleActorCapability(capID, for: rule.principal) }
                        },
                        onCopyLink: {
                            controller.copyLink(rule.joinURL ?? controller.shareLink, targetID: rule.principal)
                        },
                        onStop: {
                            Task { await controller.stopActorGrant(rule.principal) }
                        }
                    )
                }
            }
        }
    }

    private var addActorFormRow: some View {
        let isDark = colorScheme == .dark
        let canAdd = controller.draftAudienceKind == .anyone
            || !controller.draftActorName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty

        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                SettingsSegmentedControl(
                    selection: Binding(
                        get: { controller.draftAudienceKind.rawValue },
                        set: { controller.draftAudienceKind = ShareAudienceKind(rawValue: $0) ?? .actor }
                    ),
                    options: ShareAudienceKind.allCases.map { ($0.rawValue, $0.label) },
                    accessibilityLabel: "Audience type"
                )
                .frame(width: 230)

                styledInputField(
                    placeholder: controller.draftAudienceKind == .group
                        ? "Group or team name"
                        : (controller.draftAudienceKind == .anyone ? "Optional label (e.g. Guests)" : "Name"),
                    text: $controller.draftActorName,
                    isDark: isDark
                )

                Button("Add") {
                    Task {
                        await controller.addActorGrant(
                            name: controller.draftActorName,
                            audienceKind: controller.draftAudienceKind,
                            scopeID: controller.draftActorScopeID,
                            scopeTarget: controller.draftActorScopeTarget.isEmpty ? nil : controller.draftActorScopeTarget,
                            endRuleID: controller.draftActorEndRuleID,
                            customEndRule: controller.draftActorCustomEndRule.isEmpty ? nil : controller.draftActorCustomEndRule
                        )
                    }
                }
                .buttonStyle(SecondaryButton())
                .fixedSize()
                .disabled(!canAdd)

                Button("Cancel") {
                    withAnimation(Theme.Motion.snappy) {
                        controller.draftActorName = ""
                        controller.draftActorScopeTarget = ""
                        controller.draftActorCustomEndRule = ""
                        controller.isAddingActor = false
                    }
                }
                .buttonStyle(LinkButton(color: P.ink2))
            }

            HStack(spacing: 8) {
                Picker("What they see", selection: $controller.draftActorScopeID) {
                    ForEach(controller.availableScopes) { s in
                        Text(s.label).tag(s.id)
                    }
                }
                .frame(width: 170)

                if controller.draftActorScopeID == LiveSurfaceShareController.customScopeID
                    || controller.draftActorScopeID == "window"
                    || controller.draftActorScopeID == "layer" {
                    styledInputField(
                        placeholder: "Custom target",
                        text: $controller.draftActorScopeTarget,
                        isDark: isDark
                    )
                }

                Picker("Ends", selection: $controller.draftActorEndRuleID) {
                    ForEach(controller.availableEndRules) { e in
                        Text(e.id == "never" ? "Never" : e.shortLabel).tag(e.id)
                    }
                }
                .frame(width: 130)

                if controller.draftActorEndRuleID == LiveSurfaceShareController.customEndRuleID {
                    styledInputField(
                        placeholder: "Custom end rule",
                        text: $controller.draftActorCustomEndRule,
                        isDark: isDark
                    )
                }
            }
        }
        .padding(.horizontal, SettingsMetrics.rowHorizontalPadding)
        .padding(.bottom, 10)
    }

    // MARK: - Section 4: Cross-Device Continuity (Mac / Phone / Watch attention handoff)

    private var crossDeviceContinuitySection: some View {
        SettingsSection(title: "Cross-device continuity") {
            SettingsRow(
                title: "Active device",
                subtitle: "Replies and synced layers follow whichever device has your attention."
            ) {
                SettingsSegmentedControl(
                    selection: Binding(
                        get: { state.activeAttentionDevice },
                        set: { device in
                            Task { _ = await state.handoffAttention(to: device) }
                        }
                    ),
                    options: [
                        ("mac", "Mac"),
                        ("phone", "Phone"),
                        ("watch", "Watch"),
                    ],
                    accessibilityLabel: "Active continuity device"
                )
                .frame(width: 224)
            }
        }
    }

    // MARK: - Section 5: Join a shared screen

    private var joinSharedScreenSection: some View {
        let isDark = colorScheme == .dark
        return SettingsSection(title: "Join a shared screen") {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 8) {
                    styledInputField(
                        placeholder: "Paste a share link",
                        text: $controller.joinLinkDraft,
                        isDark: isDark,
                        onSubmit: { controller.joinSharedScreen() }
                    )

                    SettingHelpButton(LiveShareHelp.joinShared)

                    Button("Join") {
                        controller.joinSharedScreen()
                    }
                    .buttonStyle(SecondaryButton())
                    .fixedSize()
                    .disabled(controller.joinLinkDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    .accessibilityLabel("Join shared screen")
                }

                if let err = controller.joinError {
                    Text(err)
                        .font(T.caption)
                        .foregroundStyle(P.cutaway)
                }
            }
        .padding(.horizontal, SettingsMetrics.rowHorizontalPadding)
            .padding(.vertical, SettingsMetrics.rowVerticalPadding)
        }
    }

    private var liveReachStatusBanner: some View {
        let dotColor: Color = controller.isLoopbackRefused
            ? Color.red
            : (controller.reachScope == "lan" ? Color.orange : Color.green)
        let textColor: Color = controller.isLoopbackRefused ? P.cutaway : P.ink2

        return HStack(spacing: 8) {
            Circle()
                .fill(dotColor)
                .frame(width: 7, height: 7)
            Text(controller.plainReachStatus)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(textColor)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, SettingsMetrics.rowHorizontalPadding)
        .padding(.bottom, 10)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(controller.plainReachStatus)
    }

    // MARK: - Section 5: Collapsed-by-Default Advanced: Connection route (Open DATA from share-transports.json)

    private var advancedConnectionRouteSection: some View {
        let isDark = colorScheme == .dark
        return DisclosureGroup(isExpanded: $controller.isAdvancedRouteExpanded) {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 8) {
                    Text("Connection route")
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(P.ink)
                    Spacer(minLength: 8)
                    Picker("", selection: $controller.selectedRouteID) {
                        Text("Automatic (best available)").tag(LiveSurfaceShareController.autoRouteID)
                        ForEach(controller.availableRoutes) { route in
                            Text("\(route.label) · \(controller.plainScopeLabel(for: route.reachScope))")
                                .tag(route.id)
                        }
                    }
                    .labelsHidden()
                    .frame(width: 280)
                    .accessibilityLabel("Connection route")
                }

                VStack(alignment: .leading, spacing: 5) {
                    Text("Custom self-hosted HTTPS relay URL (optional)")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(P.ink2)
                    HStack(spacing: 8) {
                        styledInputField(
                            placeholder: "https://share.your-domain.example",
                            text: $controller.customRelayURL,
                            isDark: isDark
                        )
                        Button("Test route") {
                            Task { await controller.testSelectedRoute() }
                        }
                        .buttonStyle(SecondaryButton())
                        .fixedSize()
                        .accessibilityLabel("Test connection route")
                    }
                }

                if let testStatus = controller.routeTestStatus {
                    Text(testStatus)
                        .font(T.caption)
                        .foregroundStyle(P.ink2)
                }
            }
            .padding(.top, 8)
            .padding(.horizontal, 4)
        } label: {
            Text("Advanced: Connection route")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(P.ink2)
        }
        .padding(.horizontal, SettingsMetrics.rowHorizontalPadding)
        .padding(.vertical, 8)
        .accessibilityLabel("Advanced: Connection route")
    }

    @ViewBuilder
    private func styledInputField(
        placeholder: String,
        text: Binding<String>,
        isDark: Bool,
        onSubmit: (() -> Void)? = nil
    ) -> some View {
        Group {
            if staticSnapshot {
                Text(text.wrappedValue.isEmpty ? placeholder : text.wrappedValue)
                    .font(.system(size: 12.5))
                    .foregroundStyle(text.wrappedValue.isEmpty ? P.ink3 : P.ink)
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                TextField(placeholder, text: text)
                    .textFieldStyle(.plain)
                    .font(.system(size: 12.5))
                    .foregroundStyle(P.ink)
                    .onSubmit { onSubmit?() }
            }
        }
        .padding(.horizontal, 10)
        .frame(height: 28)
        .background(
            RoundedRectangle(cornerRadius: Theme.Radius.button, style: .continuous)
                .fill(isDark ? Color.white.opacity(0.065) : Color.black.opacity(0.045))
        )
        .overlay(
            RoundedRectangle(cornerRadius: Theme.Radius.button, style: .continuous)
                .strokeBorder(P.glassBorder, lineWidth: 0.5)
        )
    }
}

// MARK: - Granular Capability Controls

private struct CapabilityToggleCell: View {
    let capability: SharingCapabilityDefinition
    let enabled: Bool
    let onToggle: () -> Void
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let isDark = colorScheme == .dark
        let cornerInset: CGFloat = 6
        let checkRadius: CGFloat = 4
        let outerRadius = Theme.Radius.concentricOuter(inner: checkRadius, inset: cornerInset) // 10pt
        Button(action: onToggle) {
            HStack(spacing: 8) {
                ZStack {
                    RoundedRectangle(cornerRadius: checkRadius, style: .continuous)
                        .fill(enabled
                            ? (isDark ? Color.white : P.ink)
                            : (isDark ? Color.white.opacity(0.08) : Color.black.opacity(0.05)))
                    RoundedRectangle(cornerRadius: checkRadius, style: .continuous)
                        .strokeBorder(enabled ? Color.clear : P.glassBorder, lineWidth: 0.75)
                    if enabled {
                        Image(systemName: "checkmark")
                            .font(.system(size: 9.5, weight: .bold))
                            .foregroundStyle(isDark ? Color.black : Color.white)
                    }
                }
                .frame(width: 16, height: 16)

                HStack(spacing: 5) {
                    Text(capability.label)
                        .font(.system(size: 12.5, weight: enabled ? .semibold : .regular))
                        .foregroundStyle(enabled ? P.ink : P.ink2)
                        .lineLimit(1)
                    if capability.requiresApproval {
                        Text("Asks first")
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(P.ink3)
                    }
                }
                Spacer(minLength: 0)
            }
            .padding(.leading, cornerInset)
            .padding(.vertical, cornerInset)
            .padding(.trailing, 10)
            .background(
                RoundedRectangle(cornerRadius: outerRadius, style: .continuous)
                    .fill(isDark ? Color.white.opacity(0.04) : Color.black.opacity(0.025))
            )
            .overlay(
                RoundedRectangle(cornerRadius: outerRadius, style: .continuous)
                    .strokeBorder(isDark ? Color.white.opacity(0.07) : Color.black.opacity(0.06), lineWidth: 0.5)
            )
            .contentShape(RoundedRectangle(cornerRadius: outerRadius, style: .continuous))
        }
        .buttonStyle(.plain)
        .help(capability.description)
        .accessibilityLabel(capability.label)
        .accessibilityValue(enabled ? "Allowed" : "Not allowed")
    }
}

/// One uniform custom access row (person, AI, group, or anyone — identical layout).
private struct ActorAccessRuleRow: View {
    let rule: ActorShareGrant
    let capabilities: [SharingCapabilityDefinition]
    let targetLabel: String
    let endLabel: String
    let copied: Bool
    let allowCopy: Bool
    let onToggleCapability: (String) -> Void
    let onCopyLink: () -> Void
    let onStop: () -> Void
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                if let provider = rule.provider {
                    ActorIdentityStack(
                        actorId: rule.displayName,
                        size: 24,
                        status: .idle,
                        speechLevel: 0,
                        provider: provider
                    )
                } else {
                    SettingsSidebarIconTile(
                        symbol: rule.audienceKind == .group ? "person.3.fill" : (rule.audienceKind == .anyone ? "globe" : "person.fill"),
                        selected: false,
                        size: 24
                    )
                }

                HStack(spacing: 6) {
                    Text(rule.displayName)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(P.ink)
                        .lineLimit(1)
                    Text("·")
                        .foregroundStyle(P.ink3)
                    Text(targetLabel)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(P.ink2)
                        .lineLimit(1)
                    Text("·")
                        .foregroundStyle(P.ink3)
                    Text(endLabel)
                        .font(.system(size: 11, weight: .regular))
                        .foregroundStyle(P.ink3)
                        .lineLimit(1)
                }

                Spacer(minLength: 8)

                if rule.joinURL != nil && allowCopy {
                    Button(copied ? "Copied" : "Copy link", action: onCopyLink)
                        .buttonStyle(SecondaryButton())
                        .fixedSize()
                }

                Button("Stop", action: onStop)
                    .buttonStyle(LinkButton(color: P.ink3))
                    .fixedSize()
            }

            HStack(spacing: 5) {
                ForEach(capabilities) { cap in
                    ActorCapabilityChip(
                        actorName: rule.displayName,
                        capability: cap,
                        active: rule.capabilities.contains(cap.id),
                        onToggle: { onToggleCapability(cap.id) }
                    )
                }
                Spacer(minLength: 0)
            }
        }
        .padding(.horizontal, SettingsMetrics.rowHorizontalPadding)
        .padding(.vertical, 10)
    }
}

private struct ActorCapabilityChip: View {
    let actorName: String
    let capability: SharingCapabilityDefinition
    let active: Bool
    let onToggle: () -> Void
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let isDark = colorScheme == .dark
        let fill: Color = active
            ? (isDark ? Color.white.opacity(0.14) : Color.black.opacity(0.08))
            : (isDark ? Color.white.opacity(0.04) : Color.black.opacity(0.03))
        let stroke: Color = active
            ? (isDark ? Color.white.opacity(0.18) : Color.black.opacity(0.14))
            : Color.clear

        Button(action: onToggle) {
            HStack(spacing: 3.5) {
                if active {
                    Image(systemName: "checkmark")
                        .font(.system(size: 8.5, weight: .bold))
                }
                Text(capability.shortLabel)
                    .font(.system(size: 11, weight: active ? .semibold : .regular))
                    .lineLimit(1)
            }
            .foregroundStyle(active ? P.ink : P.ink3)
            .padding(.horizontal, 8)
            .frame(height: 22)
            .background(RoundedRectangle(cornerRadius: Theme.Radius.chip, style: .continuous).fill(fill))
            .overlay(RoundedRectangle(cornerRadius: Theme.Radius.chip, style: .continuous).strokeBorder(stroke, lineWidth: 0.5))
        }
        .buttonStyle(TactilePressStyle())
        .help(capability.description)
        .accessibilityLabel("\(actorName): \(capability.label)")
        .accessibilityValue(active ? "Allowed" : "Not allowed")
    }
}

// MARK: - Native Crisp QR Code Popover (Offline CIQRCodeGenerator)

struct ShareQRCodePopoverContent: View {
    let link: String

    var body: some View {
        VStack(spacing: 10) {
            if let qrImage = ShareQRCodeGenerator.makeNSImage(from: link, pixelSize: 220) {
                Image(nsImage: qrImage)
                    .interpolation(.none)
                    .resizable()
                    .scaledToFit()
                    .frame(width: 200, height: 200)
                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            } else {
                Text("No active share link")
                    .font(T.callout)
                    .foregroundStyle(P.ink2)
                    .frame(width: 200, height: 120)
            }

            Text("Scan with your phone to join")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(P.ink)

            if !link.isEmpty {
                Text(link)
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(P.ink3)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .frame(maxWidth: 200)
            }
        }
        .padding(14)
        .background(P.surface)
    }
}

// MARK: - Standalone Pre-Connection Disclosure Window

/// Shown once before the first connection when a new model recipient requires disclosure approval.
struct DisclosureView: View {
    @ObservedObject var state: AppState
    var done: () -> Void = {}
    @ViewState private var apps: [String] = []

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 10) {
                DropMark(size: 28)
                Text("Before xdive starts").font(T.title).foregroundStyle(P.ink)
            }
            .padding(.bottom, 14)

            Text(state.disclosureText)
                .font(T.body).foregroundStyle(P.ink)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
                .padding(.bottom, state.disclosureNewLine == nil ? 10 : 4)
            if let new = state.disclosureNewLine {
                Text(new).font(T.callout.weight(.semibold)).foregroundStyle(P.ink).padding(.bottom, 10)
            }
            if state.captureMode == .app {
                HStack(spacing: 8) {
                    Text("App to share").font(T.callout).foregroundStyle(P.ink2)
                    Picker("", selection: $state.privateApp) {
                        Text("Pick an app").tag("")
                        ForEach(apps, id: \.self) { Text($0).tag($0) }
                    }
                    .labelsHidden().frame(width: 200)
                    .accessibilityLabel("App to share in Private mode")
                }
                .padding(.bottom, 6)
                Text(state.sendingText).font(T.callout).foregroundStyle(P.ink2).padding(.bottom, 12)
            } else {
                Text(Disclosure.privateModeHint).font(T.callout).foregroundStyle(P.ink2).padding(.bottom, 12)
            }
            HStack(spacing: 10) {
                Button("I understand") {
                    state.acceptDisclosure()
                    done()
                }
                .buttonStyle(PrimaryButton())
                .disabled(state.captureMode == .app && state.sharedApp == nil)
                Button(state.captureMode == .screen ? "Use Private mode instead" : "Share the whole screen") {
                    state.captureMode = state.captureMode == .screen ? .app : .screen
                }
                .buttonStyle(LinkButton())
            }
            Spacer(minLength: 0)
        }
        .padding(28)
        .frame(width: 480, height: 250, alignment: .topLeading)
        .background(P.surface)
        .onAppear { apps = SettingsView.appChoices(state.privateApp) }
    }
}
