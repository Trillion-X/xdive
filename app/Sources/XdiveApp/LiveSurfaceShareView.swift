import AppKit
import AVFoundation
import Combine
import ScreenLookMacChrome
import SharedCameraBus
import SwiftUI
import TrillionScreens
import XdiveClient
import XdiveCore
import struct XdiveRoomKit.RoomFragmentLink
import class XdiveRoomKit.RoomItemReporter
import struct XdiveRoomKit.SharedSurface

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
/// Everyone sees the same shared screen; `capabilities` and `endRuleID` come from `sharing-grants-schema.json`.
struct ActorShareGrant: Identifiable, Equatable, Sendable {
    var id: String { principal }
    var principal: String
    var displayName: String
    var audienceKind: ShareAudienceKind = .actor
    var provider: String?
    var capabilities: Set<String>
    var endRuleID: String
    var joinURL: String?
}

// MARK: - Live Controller (Global Live Share + `tools/share-live-screens-and-surfaces` Universal Access Model)

/// The room this Mac opened, or the friend's room it is in.
enum RoomSide: Hashable, Sendable { case mine, friends }

/// What this Mac shows and says in one of them.
struct InRoom {
    var shared: [AlsoShared] = []
    var more: [MoreToShare] = []
    var note: String?
    var isTalking = false
}

/// A camera, screen or window of this Mac that can be shown in a room.
struct MoreToShare: Identifiable, Hashable, Sendable {
    let scopeID: String
    let target: String
    /// What the owner sees, "App: title" for a window. Shown on this Mac only.
    let name: String
    /// What friends see: never a window's own title.
    let title: String
    var id: String { "\(scopeID):\(target)" }
}

struct AlsoShared: Identifiable, Hashable, Sendable {
    let surfaceID: String
    let what: MoreToShare
    var id: String { surfaceID }
}

@MainActor
final class LiveSurfaceShareController: ObservableObject {
    typealias Transport = (_ payload: [String: Any]) async throws -> [String: Any]
    typealias URLOpener = (_ url: URL) -> Bool

    static let autoRouteID = "auto"

    static let loopbackRefusalCopy = "This Mac only — connect internet relay to share remotely"
    static let globalLiveCopy = "Live • Anyone with link can join"
    static let lanOnlyCopy = "Same Wi-Fi only — teammates outside your network cannot open this link"

    let policyRegistry: SharingPolicyRegistry
    let videoSender: RoomVideoSender

    @Published var isSharing: Bool = false
    /// The room's link is ready and nobody has it yet, so nothing is sent.
    @Published private(set) var isLinkOnly = false
    /// The screen is being shared: a room is open and its link has been handed out.
    var isLive: Bool { isSharing && !isLinkOnly }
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
    /// Apps kept out of a whole-screen share, by bundle id, with their names. Remembered on this Mac.
    @Published var keptOutApps: [String: String] = ScreenKeepOutStore.load() {
        didSet { ScreenKeepOutStore.save(keptOutApps) }
    }
    /// Single windows kept out of this share only: their ids do not survive a restart.
    @Published var keptOutWindowIDs: Set<UInt32> = []
    /// Password managers stay out by themselves. These the owner wants shown, by bundle id. Remembered on this Mac.
    @Published var shownManagers = ScreenKeepOutStore.loadShownManagers() {
        didSet { ScreenKeepOutStore.saveShownManagers(shownManagers) }
    }
    /// The open apps and their windows, as the screen reported them when the picker last looked.
    @Published private var openKeepOut = ScreenKeepOutSnapshot(apps: [], windows: [])
    /// The keep-out list: open apps by bundle id, and remembered apps that are closed now, by their saved name.
    var keepOutRows: [ScreenKeepOutAppRow] {
        ScreenKeepOut.rows(openKeepOut, ownProcessID: ProcessInfo.processInfo.processIdentifier, remembered: keptOutApps)
    }
    /// Default permissions for everyone with a link: open set of capability IDs loaded from `sharing-grants-schema.json`.
    @Published var masterCapabilities: Set<String>
    /// What you share (`entire_screen`, `display`, or `window`).
    @Published var selectedScopeID: String {
        didSet { if selectedScopeID != oldValue { selectedScopeTarget = "" } }
    }
    /// The display, app or window id, when one is shared.
    @Published var selectedScopeTarget: String = ""
    /// The windows the owner can pick for a window share (see refreshWindowChoices).
    @Published var windowChoices: [ActorSurfaceWindowCandidate] = []
    /// When it ends (`never`, `1h`, `8h`).
    @Published var selectedEndRuleID: String
    /// Custom per-person, per-group, or everyone rules.
    @Published var actorGrants: [ActorShareGrant] = []
    @Published var isAddingActor: Bool = false
    @Published var draftAudienceKind: ShareAudienceKind = .actor
    @Published var draftActorName: String = ""
    @Published var draftActorEndRuleID: String = "never"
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
    /// This Mac is in somebody else's room.
    @Published private(set) var isInFriendsRoom = false
    /// Where joining stands, beside the box the link was pasted in.
    @Published private(set) var joinNote: String?
    private let guestRoom: RoomVideoSender
    private let mayHearMe: @MainActor () async -> Bool
    private let maySeeMe: @MainActor () async -> Bool
    private let openCameras: () -> [CameraDeviceDescriptor]
    private let openWindows: @MainActor () async -> [ActorSurfaceWindowCandidate]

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
    /// The surface as it was published, so the sender can re-send its bounds when the window or display moves.
    private var activeSurfaceSpec: [String: Any] = [:]
    /// While a share is on: this computer's cursors reach the room (`itemReporter`), and friends' cursors show here.
    private var cursorPort: LiveCursorRoomPort?
    private var itemReporter: RoomItemReporter?
    @Published private var rooms: [RoomSide: InRoom] = [:]
    func inRoom(_ side: RoomSide) -> InRoom { rooms[side] ?? InRoom() }
    private func engine(_ side: RoomSide) -> RoomVideoSender { side == .mine ? videoSender : guestRoom }
    private func isOpen(_ side: RoomSide) -> Bool { side == .mine ? isLive : isInFriendsRoom }
    private var screensSeen: [RoomSide: [SharedScreen]] = [:]
    private var endTimer: Task<Void, Never>?
    /// What the waiting link was made for.
    private var linkChoices: [String] = []
    private var choices: [String] {
        [selectedScopeID, selectedScopeTarget, selectedEndRuleID, selectedRouteID, customRelayURL] + masterCapabilities.sorted()
    }

    init(
        appState: AppState? = nil,
        policyRegistry: SharingPolicyRegistry = .shared,
        videoSender: RoomVideoSender? = nil,
        guestRoom: RoomVideoSender? = nil,
        mayHearMe: @escaping @MainActor () async -> Bool = { await AVCaptureDevice.requestAccess(for: .audio) },
        maySeeMe: @escaping @MainActor () async -> Bool = { await AVCaptureDevice.requestAccess(for: .video) },
        openCameras: @escaping () -> [CameraDeviceDescriptor] = { CameraDeviceSelector.discoverSystemDevices() },
        openWindows: @escaping @MainActor () async -> [ActorSurfaceWindowCandidate] = { await ScreenCaptureKitSurfaceBackend.shared.listWindowCandidates() },
        transport: Transport? = nil,
        openURL: @escaping URLOpener = { NSWorkspace.shared.open($0) }
    ) {
        self.appState = appState
        self.policyRegistry = policyRegistry
        self.guestRoom = guestRoom ?? RoomVideoSender(
            guestKeys: FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".xdive/room-guest-keys"))
        self.mayHearMe = mayHearMe
        self.maySeeMe = maySeeMe
        self.openCameras = openCameras
        self.openWindows = openWindows
        self.videoSender = videoSender ?? RoomVideoSender(
            personKeyFile: FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".xdive/room-person-key.json"))
        // Every sender gets the room's bitrate ceiling, so nothing runs at WebRTC's default.
        self.videoSender.maxBitrateBps = policyRegistry.videoMaxBitrateBps
        self.customTransport = transport
        self.openURL = openURL
        self.masterCapabilities = policyRegistry.defaultCapabilityIDs
        self.selectedScopeID = policyRegistry.scopes.first?.id ?? "entire_screen"
        self.selectedEndRuleID = policyRegistry.endRules.first?.id ?? "never"
        self.availableRoutes = policyRegistry.transportRoutes
        // Room messages and surface updates go to the daemon through the same call as every other operation.
        self.videoSender.daemon = { [weak self] payload in
            _ = try? await self?.send(payload)
        }
        // Room frames go on the owner's web socket, not the control socket (room-messages.md).
        self.videoSender.frameSink = { frame in ClientSession.current?.sendRoomFrame(frame) }
        ClientSession.roomMessageOut = { [weak self] message in
            // Only the room being shared. A message for any other room is ignored.
            guard RoomFrames.isForShare(message, roomID: self?.roomID) else { return }
            self?.videoSender.deliverRoomMessage(
                toActor: message.to_actor, fromActor: message.from_actor, lane: message.lane, payload: message.payload
            )
        }
        // Friends' cursors come in only for the room being shared (room.cursor.show / room.cursor.forget).
        ClientSession.roomCursorShow = { [weak self] frame in
            guard let self, frame.roomID == self.roomID else { return }
            self.cursorPort?.showFriendCursor(frame)
        }
        ClientSession.roomCursorForget = { [weak self] room, whose in
            guard let self, room == self.roomID else { return }
            self.cursorPort?.forgetFriend(whose)
        }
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

    /// Everyone with a link can see the screen, so that is not a choice.
    var availableCapabilities: [SharingCapabilityDefinition] {
        policyRegistry.capabilities.filter { $0.id != "can_view_stream" }
    }

    var availableScopes: [SharingScopeDefinition] { policyRegistry.scopes }

    var availableEndRules: [SharingEndRuleDefinition] { policyRegistry.endRules }

    /// False while an app or display still has to be picked.
    var canStart: Bool { !activeScopeDefinition.needsTarget || !selectedScopeTarget.isEmpty }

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

    /// The windows the owner can pick (window shares only). A saved choice whose window is gone is cleared, so it goes back
    /// to "Pick a window" and shares nothing. Returns true when the picked window is still there (or no window is needed).
    @discardableResult
    func refreshWindowChoices() async -> Bool {
        guard selectedScopeID == "window" else {
            windowChoices = []
            return true
        }
        let chosen = selectedScopeTarget
        let own = Bundle.main.bundleIdentifier
        let all = await openWindows()
        // The scope may have changed while the list was read.
        guard selectedScopeID == "window" else { return true }
        windowChoices = all.filter { RoomWindowChoice.isShareable($0, ownBundleID: own) }
        selectedScopeTarget = RoomWindowChoice.choiceAfterRefresh(scopeID: selectedScopeID, chosen: chosen, windows: windowChoices)
        return !chosen.isEmpty && selectedScopeTarget == chosen
    }

    /// The name friends see: a window's app name, never its title or its id.
    var friendFacingTarget: String? {
        guard selectedScopeID == "window" else { return selectedScopeTarget.isEmpty ? nil : selectedScopeTarget }
        return windowChoices.first(where: { String($0.windowID) == selectedScopeTarget })?.appName
    }

    /// What the owner sees for the share: "App: title" for a window. Shown on this Mac only.
    var ownerShareLabel: String {
        if selectedScopeID == "window", let window = windowChoices.first(where: { String($0.windowID) == selectedScopeTarget }) {
            return window.title.isEmpty ? window.appName : "\(window.appName): \(window.title)"
        }
        return selectedScopeTarget.isEmpty ? "The screen" : selectedScopeTarget
    }

    var availableDisplayNames: [String] {
        let names = NSScreen.screens.map(\.localizedName).filter { !$0.isEmpty }
        return names.isEmpty ? ["Main Display"] : names
    }

    func endRuleLabel(for endRuleID: String) -> String {
        let rule = availableEndRules.first { $0.id == endRuleID }
        return (endRuleID == "never" ? rule?.label : rule?.shortLabel) ?? "Until stopped"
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

    /// Keeping apps out applies to a whole screen (a display surface), before the share and during it.
    var keepsOutOfWholeScreen: Bool {
        activeScopeDefinition.surfaceKind == "display" || rooms.values.contains { $0.shared.contains { $0.what.scopeID == "display" } }
    }

    var keepOutInputs: ScreenKeepOutInputs {
        ScreenKeepOutInputs(bundleIDs: Set(keptOutApps.keys), windowIDs: keptOutWindowIDs, shownManagers: shownManagers)
    }

    func isKeptOut(_ row: ScreenKeepOutAppRow) -> Bool {
        guard let bundleID = row.bundleID else { return false }
        return keptOutApps[bundleID] != nil || row.isPasswordManager && !shownManagers.contains(bundleID)
    }

    func setKeptOutApp(_ row: ScreenKeepOutAppRow, _ on: Bool) {
        guard let bundleID = row.bundleID else { return }
        keptOutApps[bundleID] = on && !row.isPasswordManager ? row.name : nil
        if row.isPasswordManager {
            if on { shownManagers.remove(bundleID) } else { shownManagers.insert(bundleID) }
        }
        applyKeepOut()
    }

    func setKeptOutWindow(_ windowID: UInt32, _ on: Bool) {
        if on { keptOutWindowIDs.insert(windowID) } else { keptOutWindowIDs.remove(windowID) }
        applyKeepOut()
    }

    /// The running whole-screen share gets the new choice now. Nothing is kept out of a window share.
    private func applyKeepOut() {
        guestRoom.setKeepOut(keepOutInputs)
        guard isSharing, keepsOutOfWholeScreen else { return }
        videoSender.setKeepOut(keepOutInputs)
    }

    func refreshKeepOutRows() async {
        openKeepOut = await ScreenCaptureKitSurfaceBackend.shared.keepOutCatalog()
    }

    func toggleMasterCapability(_ capabilityID: String) async {
        let before = masterCapabilities
        masterCapabilities.formSymmetricDifference([capabilityID])
        guard isSharing else { return }
        if await !changeAccess(of: "link", to: masterCapabilities) { masterCapabilities = before }
    }

    func toggleActorCapability(_ capabilityID: String, for principal: String) async {
        guard let idx = actorGrants.firstIndex(where: { $0.principal == principal }) else { return }
        let before = actorGrants[idx].capabilities
        actorGrants[idx].capabilities.formSymmetricDifference([capabilityID])
        guard isSharing else { return }
        if await !changeAccess(of: principal, to: actorGrants[idx].capabilities),
           let idx = actorGrants.firstIndex(where: { $0.principal == principal }) {
            actorGrants[idx].capabilities = before
        }
    }

    /// Changes what a link that is already out may do. The link stays the same.
    private func changeAccess(of principal: String, to capabilities: Set<String>) async -> Bool {
        let request: [String: Any] = [
            "op": "surface_acl",
            "actor_id": principal,
            "acl_mode": policyRegistry.wireACLMode(for: capabilities),
        ]
        let reply = try? await send(request)
        let changed = reply?["ok"] as? Bool == true
        statusNote = changed ? nil : "Couldn't change that. Try again."
        return changed
    }

    @discardableResult
    func addActorGrant(
        name rawName: String,
        audienceKind: ShareAudienceKind = .actor,
        endRuleID: String? = nil,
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
        let resolvedEndRule = endRuleID ?? selectedEndRuleID
        let resolvedCaps = capabilities ?? masterCapabilities

        var rule = ActorShareGrant(
            principal: principal,
            displayName: display,
            audienceKind: audienceKind,
            provider: nil,
            capabilities: resolvedCaps,
            endRuleID: resolvedEndRule,
            joinURL: nil
        )

        if isSharing {
            guard let link = await invite(rule) else {
                statusNote = "Couldn't add \(display). Try again."
                return nil
            }
            rule.joinURL = link
        }

        actorGrants.removeAll { $0.principal == rule.principal }
        actorGrants.append(rule)
        draftActorName = ""
        isAddingActor = false
        statusNote = "Added access for \(display)."
        return rule
    }

    /// Ends one person's access. They stay listed when the sharing server did not confirm it.
    func stopActorGrant(_ principal: String) async {
        guard let rule = actorGrants.first(where: { $0.principal == principal }) else { return }
        if isSharing {
            let request = ["op": "share_revoke", "target_type": "surface-room", "actor_id": principal]
            guard let reply = try? await send(request), reply["ok"] as? Bool == true else {
                statusNote = "\(rule.displayName) still has access. Try again, or stop sharing."
                return
            }
        }
        actorGrants.removeAll { $0.principal == principal }
        statusNote = "Stopped access for \(rule.displayName)."
    }

    /// Makes a person's own link, or returns nil when that failed.
    private func invite(_ rule: ActorShareGrant) async -> String? {
        var request: [String: Any] = [
            "op": "surface_join",
            "actor_id": rule.principal,
            "actor_kind": rule.audienceKind.rawValue,
            "acl_mode": policyRegistry.wireACLMode(for: rule.capabilities),
        ]
        request["ttl_seconds"] = seconds(for: rule.endRuleID)
        guard let reply = try? await send(request), let link = reply["join_url"] as? String, !link.isEmpty else {
            return nil
        }
        if let idx = actorGrants.firstIndex(where: { $0.principal == rule.principal }) {
            actorGrants[idx].joinURL = link
        }
        // The owner invited them again here, so they may connect again. Only this path lifts a removal.
        videoSender.allowAgain(rule.principal)
        return link
    }

    private func seconds(for endRuleID: String) -> Int {
        availableEndRules.first { $0.id == endRuleID }?.ttlSeconds ?? 86_400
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
    /// makes a new one (`surface_share`) when none is active. The screen is not sent until `linkHandedOut()`.
    @discardableResult
    func ensureShareLink() async -> Bool {
        let outOfDate = isLinkOnly && linkChoices != choices
        if !outOfDate {
            guard !isBusy else { return isSharing }
            await refresh()
            if isSharing, let link = shareLink, !link.isEmpty { return true }
        }
        return await startSharing(linkOnly: true)
    }

    /// Someone may open the link now, so the screen is sent from here on.
    func linkHandedOut() {
        guard isLinkOnly else { return }
        isLinkOnly = false
        Task { await startMediaProducerIfReady() }
    }

    @discardableResult
    func startSharing(forceProbe: Bool = false, linkOnly: Bool = false) async -> Bool {
        guard !isBusy else { return false }
        guard canStart else {
            statusNote = "Pick what to share first."
            return false
        }
        isBusy = true
        statusNote = nil
        defer { isBusy = false }

        if isLinkOnly, let roomID {
            _ = try? await send(["op": "surface_stop", "room_id": roomID])
        }
        if selectedScopeID == "window" {
            // Checked again now: the window may have closed since it was picked.
            guard await refreshWindowChoices() else {
                statusNote = "That window is closed now. Pick a window again."
                return false
            }
        }
        let aclMode = defaultACLMode
        let madeFor = choices
        let surfaceSpec = Self.surfaceSpec(
            scope: activeScopeDefinition,
            target: selectedScopeTarget.isEmpty ? nil : selectedScopeTarget,
            titleOverride: friendFacingTarget,
            aclMode: aclMode
        )
        activeSurfaceID = (surfaceSpec["surface_id"] as? String) ?? "surf-main-display"
        activeSurfaceSpec = surfaceSpec

        var payload: [String: Any] = [
            "op": "surface_share",
            "host_actor": hostActorID,
            "peer_actor": "link",
            "peer_acl": aclMode,
            "surfaces": [surfaceSpec],
            "ttl_seconds": seconds(for: selectedEndRuleID),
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
        do {
            let reply = try await send(payload)
            isOffline = false
            applyShareReply(reply)
            isLinkOnly = linkOnly && isSharing
            linkChoices = madeFor
            if isSharing {
                statusNote = isLoopbackRefused ? Self.loopbackRefusalCopy : plainReachStatus
            }
            let grantsToSync = actorGrants
            Task { @MainActor [weak self] in
                guard let self else { return }
                for rule in grantsToSync where await self.invite(rule) == nil {
                    self.statusNote = "Couldn't make a link for \(rule.displayName)."
                }
                if !self.isLinkOnly { await self.startMediaProducerIfReady() }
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
            return await startSharing(forceProbe: true, linkOnly: isLinkOnly)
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

        endTimer?.cancel()
        // Nothing more leaves from this computer's cursors, and friends' cursors go from this screen.
        cursorPort?.disconnectShare()
        cursorPort?.forgetFriend(nil)
        videoSender.onSurfaceMoved = nil
        itemReporter?.stopSharing()
        cursorPort = nil
        itemReporter = nil
        // Single windows kept out were for this share only.
        keptOutWindowIDs = []
        // Immediately halt live ScreenCaptureKit / fallback capture and wipe E2EE key in memory (<5 ms)
        videoSender.stop()
        left(.mine)
        isStreamingMedia = false
        activeSignalOrigin = nil
        activeHostToken = nil
        activeE2EEKey = nil

        do {
            _ = try await send(["op": "surface_stop"])
            isSharing = false
            isLinkOnly = false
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
            videoSender.stop()
            isStreamingMedia = false
            return
        }
        // Without the room's key nothing is sent, since nobody could check what arrived.
        guard let rootKey = activeE2EEKey, !rootKey.isEmpty else {
            videoSender.stop()
            isStreamingMedia = false
            await endSharing("Nothing was shared. The link has no key.")
            return
        }
        let shared = selectedScopeTarget
        let name = ownerShareLabel
        let target = RoomVideoSender.Target(
            signalOrigin: signalOrigin,
            roomID: roomID,
            surfaceID: activeSurfaceID,
            actorID: hostActorID,
            hostToken: hostToken,
            e2eeKey: rootKey,
            scopeID: selectedScopeID,
            scopeTarget: shared.isEmpty ? nil : shared,
            surface: activeSurfaceSpec,
            keepOut: keepsOutOfWholeScreen ? keepOutInputs : ScreenKeepOutInputs()
        )
        let started = await videoSender.start(target: target) { [weak self] why in
            let because = switch why {
            case RoomVideoSender.roomClosed: "the room closed. Start again for a new link"
            case RoomVideoSender.noPicture: "macOS gives no picture of your screen. Check that it's on, then start again"
            case ScreenCaptureKitSurfaceBackend.stoppedInMacOS: "you stopped it in macOS"
            default: "\(name) closed"
            }
            Task { @MainActor [weak self] in await self?.endSharing("Sharing stopped because \(because).") }
        }
        isStreamingMedia = started
        if started {
            connectCursors(roomID: roomID)
            showScreens(.mine)
        }
        if !started, isSharing, self.roomID == roomID {
            await endSharing(whyNothing(name))
        }
    }

    private func whyNothing(_ name: String) -> String {
        "Nothing was shared. " + (missing ?? (selectedScopeID == "window" ? "\(name) isn't open." : "macOS gives no picture of your screen. Check that it's on, then try again."))
    }

    /// macOS doesn't let xDive see the screen, or find the passwords on it: what to switch on. Nil: it does.
    private var missing: String? { appState.flatMap { InputReadiness.blocking($0.currentPermissions(), for: .typed) }?.full }

    /// Sharing started: this computer's cursors go to the room through `itemReporter`, and friends' cursors show here.
    private func connectCursors(roomID: String) {
        guard let cursors = appState?.overlay.cursors else { return }
        cursorPort?.disconnectShare()
        let reporter = RoomItemReporter(roomID: roomID) { body in ClientSession.current?.sendRoomItem(body) }
        // The video knows where the window is, now and when it moves; until it says so, no cursor is on it.
        reporter.startSharing(SharedSurface(surfaceID: activeSurfaceID, origin: .zero, size: .zero))
        videoSender.onSurfaceMoved = { [weak reporter] frame in reporter?.surfaceMoved(to: frame.origin, size: frame.size) }
        let port = LiveCursorRoomPort(cursors: cursors, peerName: { [weak self] id in self?.videoSender.displayName(of: id) })
        port.connectShare(reporter)
        itemReporter = reporter
        cursorPort = port
    }

    // MARK: - More than one screen, cameras and voice, in this Mac's own room and in a friend's

    /// The cameras, displays and windows that are there now and not shown in this room yet.
    func refreshMoreToShare(_ side: RoomSide = .mine) async {
        var shown = Set(inRoom(side).shared.map(\.what.id))
        if side == .mine {
            let first = selectedScopeID == "entire_screen" ? NSScreen.screens.first?.localizedName ?? "" : selectedScopeTarget
            shown.insert((selectedScopeID == "window" ? "window:" : "display:") + first)
        }
        let cameras = openCameras().map { MoreToShare(scopeID: "camera", target: $0.uniqueID, name: $0.localizedName, title: "Camera") }
        let displays = availableDisplayNames.map { MoreToShare(scopeID: "display", target: $0, name: $0, title: $0) }
        let windows = await openWindows()
            .filter { RoomWindowChoice.isShareable($0, ownBundleID: Bundle.main.bundleIdentifier) }
            .map { window in
                MoreToShare(scopeID: "window", target: String(window.windowID),
                            name: window.title.isEmpty ? window.appName : "\(window.appName): \(window.title)", title: window.appName)
            }
        guard isOpen(side) else { return }
        rooms[side, default: InRoom()].more = (cameras + displays + windows).filter { !shown.contains($0.id) }
    }

    func alsoShare(_ what: MoreToShare, in side: RoomSide = .mine) async {
        guard isOpen(side), !inRoom(side).shared.contains(where: { $0.what == what }) else { return }
        if what.scopeID == "camera", await !maySeeMe() {
            rooms[side, default: InRoom()].note = "xDive can't use your camera. Turn it on in System Settings > Privacy & Security > Camera."
            return
        }
        let id = await engine(side).share(
            scopeID: what.scopeID, scopeTarget: what.target, title: what.title,
            keepOut: what.scopeID == "display" ? keepOutInputs : ScreenKeepOutInputs()
        ) { [weak self] why in
            guard let self, isOpen(side) else { return }
            rooms[side]?.shared.removeAll { $0.what == what }
            rooms[side]?.note = switch why {
            case RoomVideoSender.noPicture: "macOS gives no picture of \(what.name), so it isn't shared any more. Check that it's on, then add it again."
            case ScreenCaptureKitSurfaceBackend.stoppedInMacOS: "\(what.name) isn't shared any more, because you stopped it in macOS."
            default: "\(what.name) closed, so it isn't shared any more."
            }
        }
        // Stopped while it was starting: the engine has let go of it already.
        guard isOpen(side) else { return }
        if let id { rooms[side, default: InRoom()].shared.append(AlsoShared(surfaceID: id, what: what)) }
        // What macOS doesn't allow is why no screen or window came. A camera asks for its own permission above.
        let notAllowed = what.scopeID == "camera" ? nil : missing
        rooms[side, default: InRoom()].note = id != nil ? nil : whyNotIn(side) ?? notAllowed ?? "\(what.name) couldn't be shared. Is it still open?"
        await refreshMoreToShare(side)
    }

    func stopAlsoSharing(_ shared: AlsoShared, in side: RoomSide = .mine) async {
        engine(side).stopSharing(shared.surfaceID)
        rooms[side]?.shared.removeAll { $0 == shared }
        rooms[side]?.note = nil
        await refreshMoreToShare(side)
    }

    /// Talk, or stop talking. macOS asks for the microphone the first time.
    func toggleTalking(in side: RoomSide = .friends) async {
        let wanted = !inRoom(side).isTalking
        guard isOpen(side) else { return }
        if wanted, await !mayHearMe() {
            rooms[side, default: InRoom()].note = "xDive can't use your microphone. Turn it on in System Settings > Privacy & Security > Microphone."
            return
        }
        guard isOpen(side) else { return }
        engine(side).setTalking(wanted)
        let isTalking = engine(side).isTalking
        rooms[side, default: InRoom()].isTalking = isTalking
        rooms[side]?.note = wanted && !isTalking ? whyNotIn(side) : nil
    }

    private func whyNotIn(_ side: RoomSide) -> String? {
        guard engine(side).ready else { return "Still joining. Try again in a moment." }
        return side == .mine || guestRoom.mayPoint ? nil : "Your link only lets you watch and listen. Ask for one that lets you join in."
    }

    /// What the others in this room show opens in the viewer, the first time by itself.
    private func showScreens(_ side: RoomSide) {
        var hasShown = false
        let room = engine(side)
        room.onScreens = { [weak self, weak room] screens in
            guard let self, let room, let appState else { return }
            screensSeen[side] = screens.map { screen in
                let name = screen.name ?? "Your friend"
                let view = {
                    RoomPointerView(RoomScreenView(screen), others: room.others, surfaceID: screen.surfaceID,
                                    mayPoint: { room.mayPoint }, show: { room.show($0, on: screen) })
                }
                guard let size = screen.size else { return SharedScreen(id: screen.id, name: name, view: view) }
                return SharedScreen(id: screen.id, name: name, size: size, view: view)
            }
            appState.actorSurfaceHub.shared = screensSeen.values.flatMap { $0 }
            guard !hasShown, !screens.isEmpty else { return }
            hasShown = true
            if side == .friends { joinNote = "You're in the room." }
            appState.onOpenSurfaceViewer?([])
        }
    }

    /// Nothing of this room is left on this Mac.
    private func left(_ side: RoomSide) {
        rooms[side] = nil
        screensSeen[side] = nil
        appState?.actorSurfaceHub.shared = screensSeen.values.flatMap { $0 }
    }

    /// Stops a share the person did not stop, and says why.
    private func endSharing(_ why: String) async {
        guard isSharing else { return }
        statusNote = await stopSharing() ? why : "Nothing is being sent, but the link could not be closed. Press Stop sharing."
    }

    /// The relay's passes run out at this time; stop here too, so the screen says so.
    private func stopWhenItEnds(_ reply: [String: Any]) {
        endTimer?.cancel()
        guard isSharing, let ends = (reply["ends_at_ms"] as? NSNumber)?.doubleValue else { return }
        let left = max(0, ends / 1000 - Date().timeIntervalSince1970)
        endTimer = Task { [weak self] in
            try? await Task.sleep(for: .seconds(left))
            guard !Task.isCancelled else { return }
            await self?.endSharing("Sharing ended on time.")
        }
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
        linkHandedOut()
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
        // A room opens right here. Any other link opens where links open.
        if let link = try? RoomFragmentLink.parse(url) {
            joinRoom(link)
            return true
        }
        let opened = openURL(url)
        if opened {
            statusNote = "Opened shared screen in your browser."
        } else {
            joinError = "Could not open that link."
        }
        return opened
    }

    private func joinRoom(_ link: RoomFragmentLink) {
        showScreens(.friends)
        guestRoom.onWrongHost = { [weak self] in
            self?.leaveRoom()
            self?.joinError = "This isn't the person your link came from. Ask them for a new link."
        }
        guestRoom.join(link) { [weak self] _ in
            Task { @MainActor in
                self?.leaveRoom()
                self?.joinError = "That room is closed. Ask for a new link."
            }
        }
        isInFriendsRoom = true
        joinLinkDraft = ""
        joinNote = "Joining. The screen opens as soon as somebody shares one."
    }

    func leaveRoom() {
        guestRoom.stop()
        isInFriendsRoom = false
        left(.friends)
        joinNote = nil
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
        stopWhenItEnds(reply)
    }

    private func applyListState(_ reply: [String: Any]) {
        let active = (reply["active"] as? Bool) ?? false
        isSharing = active
        if !active || reply["room_id"] as? String != roomID { isLinkOnly = false }
        stopWhenItEnds(reply)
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
        titleOverride: String?,
        aclMode: String
    ) -> [String: Any] {
        let screen = NSScreen.main ?? NSScreen.screens.first
        let frame = screen?.frame ?? CGRect(x: 0, y: 0, width: 1440, height: 900)
        let scale = screen?.backingScaleFactor ?? 2.0
        let widthPt = Int(frame.width.rounded())
        let heightPt = Int(frame.height.rounded())
        // Friends see the title: a window's app name, never its id. A window's surface id is fixed, so no id reaches friends.
        let title = titleOverride ?? target ?? screen?.localizedName ?? "Main Display"
        let surfaceID = scope.id == "window"
            ? "surf-window"
            : target.map { "surf-\($0.lowercased().replacingOccurrences(of: "[^a-z0-9]+", with: "-", options: .regularExpression))" } ?? "surf-main-display"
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
        ctrl.masterCapabilities = ["can_view_stream", "can_draw_own_layer"]
        ctrl.actorGrants = [
            ActorShareGrant(
                principal: "actor:maya",
                displayName: "Maya",
                audienceKind: .actor,
                provider: nil,
                capabilities: ["can_view_stream", "can_draw_own_layer"],
                endRuleID: "8h",
                joinURL: active ? "https://join.goxdive.com/r/room-4821-live#t=maya-cap&k=preview-e2ee-key" : nil
            ),
            ActorShareGrant(
                principal: "group:design-team",
                displayName: "Design team",
                audienceKind: .group,
                provider: nil,
                capabilities: ["can_view_stream", "can_draw_own_layer"],
                endRuleID: "never",
                joinURL: active ? "https://join.goxdive.com/r/room-4821-live#t=design-cap&k=preview-e2ee-key" : nil
            ),
            ActorShareGrant(
                principal: "actor:ada",
                displayName: "Ada",
                audienceKind: .actor,
                provider: "anthropic",
                capabilities: ["can_view_stream", "can_draw_own_layer"],
                endRuleID: "never",
                joinURL: active ? "https://join.goxdive.com/r/room-4821-live#t=ada-cap&k=preview-e2ee-key" : nil
            ),
        ]
        if active {
            ctrl.roomID = "room-4821-live"
            ctrl.rooms[.mine] = InRoom(shared: [AlsoShared(surfaceID: "surf-notes", what: MoreToShare(scopeID: "window", target: "7", name: "Notes: Plan for the week", title: "Notes"))])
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
        summary: "Creates a link that shows your screen, one display, or one app. Anyone with the link can watch until you stop or it ends."
    )
    static let whatYouShare = SettingHelpContent(
        id: "sharing.what-you-share",
        title: "What you share",
        summary: "Pick your whole screen, one display, or one app. With one app, nothing else is sent, and sharing stops when its window closes."
    )
    static let keepOut = SettingHelpContent(
        id: "sharing.keep-out",
        title: "Keep out of the picture",
        summary: "Password managers stay out by themselves. While you keep anything else out, friends don't see your menu bar."
    )
    static let whenItEnds = SettingHelpContent(
        id: "sharing.when-it-ends",
        title: "When it ends",
        summary: "The link stops working at this time, or when you click Stop. No link lasts longer than 24 hours."
    )
    static let everyoneWithLink = SettingHelpContent(
        id: "sharing.everyone-with-link",
        title: "Everyone with a link",
        summary: "Default permissions for anyone who joins with your share link, unless they have a custom access rule below."
    )
    static let customAccess = SettingHelpContent(
        id: "sharing.custom-access",
        title: "Custom access",
        summary: "Give a person, AI, or group their own link, with its own permissions and end time. Stop ends only their access."
    )
    static let joinShared = SettingHelpContent(
        id: "sharing.join-shared",
        title: "Join a shared screen",
        summary: "Paste a link somebody sent you. Their screen opens here, in xDive."
    )
}

// MARK: - Settings Pane View (Settings > Sharing)

struct LiveSurfaceShareView: View {
    @ObservedWhileSeen var state: AppState
    @ObservedWhileSeen var controller: LiveSurfaceShareController
    var onCompactTitleChange: ((Bool) -> Void)? = nil
    var staticSnapshot: Bool = false
    @ViewState private var apps: [String] = []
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

    @ViewState private var showQRPopover = false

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
                if controller.isLive {
                    HStack(spacing: ScreenLookControlMetrics.gap) {
                        if controller.isLoopbackRefused {
                            // Gate H1: Hard Loopback Refusal — disable/replace default "Copy link"
                            ScreenLookTactileButton(
                                title: "Retry connection",
                                symbol: "arrow.clockwise",
                                isBusy: controller.isBusy
                            ) {
                                Task { await controller.retryConnection() }
                            }
                        } else {
                            ScreenLookTactileButton(
                                title: controller.copiedTargetID == "default" ? "Copied" : controller.copyLinkButtonTitle,
                                symbol: controller.copiedTargetID == "default" ? "checkmark" : "doc.on.doc",
                                variant: .secondary,
                                accessibilityLabelText: "Copy share link"
                            ) {
                                controller.copyLink(controller.shareLink, targetID: "default")
                            }

                            ScreenLookTactileButton(
                                title: "QR",
                                symbol: "qrcode",
                                variant: .secondary,
                                accessibilityLabelText: "Show phone join QR code"
                            ) {
                                showQRPopover.toggle()
                            }
                            .popover(isPresented: $showQRPopover, arrowEdge: .bottom) {
                                ScreenOpener.open("screen:xdive/share-qr-popover") {
                                    ShareQRCodePopoverContent(link: controller.shareLink ?? "")
                                }
                            }
                        }

                        ScreenLookTactileButton(
                            title: "Stop",
                            variant: .secondary,
                            accessibilityLabelText: "Stop sharing"
                        ) {
                            Task { await controller.stopSharing() }
                        }
                        .disabled(controller.isBusy)
                    }
                } else {
                    ScreenLookTactileButton(
                        title: "Start sharing",
                        symbol: "rectangle.on.rectangle",
                        isBusy: controller.isBusy
                    ) {
                        Task { await controller.startSharing() }
                    }
                }
            }

            if controller.isLive {
                liveReachStatusBanner
            } else if let note = controller.statusNote {
                noteText(note) // why it stopped, or why it didn't start
            }

            SettingsRow(title: "What you share", help: LiveShareHelp.whatYouShare) {
                ScreenLookSegmentedControl(
                    selection: $controller.selectedScopeID,
                    options: controller.availableScopes.map { ($0.id, $0.shortLabel) },
                    accessibilityLabel: "What you share"
                )
                .frame(width: 316)
            }
            .disabled(controller.isLive)

            if controller.activeScopeDefinition.needsTarget {
                targetPickerRow.disabled(controller.isLive)
            }

            if controller.isLive {
                SettingsRow(title: "Your voice") { talkButton(.mine) }
                alsoShareRows(.mine)
            }

            // Only for a whole screen. It can change while the share runs, so it is not disabled when live.
            if controller.keepsOutOfWholeScreen {
                keepOutSection
            }

            SettingsRow(title: "When it ends", help: LiveShareHelp.whenItEnds) {
                ScreenLookSegmentedControl(
                    selection: $controller.selectedEndRuleID,
                    options: controller.availableEndRules.map {
                        ($0.id, $0.shortLabel)
                    },
                    accessibilityLabel: "When it ends"
                )
                .frame(width: 316)
            }
            .disabled(controller.isLive)
        }
    }

    private func noteText(_ note: String) -> some View {
        Text(note)
            .font(T.caption)
            .foregroundStyle(P.ink2)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, SettingsMetrics.rowHorizontalPadding)
            .padding(.bottom, 10)
    }

    private func talkButton(_ side: RoomSide) -> some View {
        let isTalking = controller.inRoom(side).isTalking
        return ScreenLookTactileButton(
            title: isTalking ? "Mute" : "Talk", variant: .secondary,
            accessibilityLabelText: isTalking ? "Turn your microphone off" : "Talk to the room"
        ) {
            Task { await controller.toggleTalking(in: side) }
        }
    }

    /// Cameras, screens and windows in this room, each with its own Stop.
    @ViewBuilder
    private func alsoShareRows(_ side: RoomSide) -> some View {
        let room = controller.inRoom(side)
        ForEach(room.shared) { shared in
            SettingsRow(title: shared.what.name) {
                ScreenLookTactileButton(title: "Stop", variant: .secondary, accessibilityLabelText: "Stop sharing \(shared.what.name)") {
                    Task { await controller.stopAlsoSharing(shared, in: side) }
                }
            }
        }
        SettingsRow(title: side == .mine ? "Also share" : "Share") {
            Picker("", selection: Binding<MoreToShare?>(
                get: { nil },
                set: { what in if let what { Task { await controller.alsoShare(what, in: side) } } }
            )) {
                Text("Pick a camera, screen or window").tag(MoreToShare?.none)
                ForEach(room.more) { what in Text(what.name).tag(MoreToShare?.some(what)) }
            }
            .labelsHidden()
            .frame(width: 236)
            .accessibilityLabel(side == .mine ? "Also share" : "Share in the room")
        }
        .task { await controller.refreshMoreToShare(side) }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didActivateApplicationNotification)) { _ in
            Task { await controller.refreshMoreToShare(side) }
        }
        if let note = room.note { noteText(note) }
    }

    /// "Keep out of the picture": the open apps and their windows, each with a switch.
    private var keepOutSection: some View {
        VStack(alignment: .leading, spacing: 0) {
            SettingsRow(title: "Keep out of the picture", help: LiveShareHelp.keepOut) { EmptyView() }
            ForEach(controller.keepOutRows) { app in
                if app.bundleID != nil {
                    SettingsToggleRow(title: app.name, isOn: Binding(
                        get: { controller.isKeptOut(app) },
                        set: { controller.setKeptOutApp(app, $0) }
                    ))
                }
                ForEach(app.windows) { window in
                    SettingsToggleRow(title: window.title.isEmpty ? app.name : window.title, isOn: Binding(
                        get: { controller.keptOutWindowIDs.contains(window.windowID) },
                        set: { controller.setKeptOutWindow(window.windowID, $0) }
                    ))
                }
            }
        }
        .task { await controller.refreshKeepOutRows() }
        // Apps that open or close while the picker is showing: the list is read again.
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didLaunchApplicationNotification)) { _ in
            Task { await controller.refreshKeepOutRows() }
        }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didTerminateApplicationNotification)) { _ in
            Task { await controller.refreshKeepOutRows() }
        }
    }

    private var targetPickerRow: some View {
        let scope = controller.activeScopeDefinition
        let isDisplay = scope.id == "display"
        let isWindow = scope.id == "window"
        let names = isDisplay ? controller.availableDisplayNames : apps.keeping(controller.selectedScopeTarget)
        return SettingsRow(title: scope.label) {
            Picker("", selection: $controller.selectedScopeTarget) {
                if isWindow {
                    // Tagged by window id: the share is of this window, never of another one from the same app.
                    Text("Pick a window").tag("")
                    ForEach(controller.windowChoices, id: \.windowID) { window in
                        Text(window.title.isEmpty ? window.appName : "\(window.appName): \(window.title)")
                            .tag(String(window.windowID))
                    }
                } else {
                    Text(isDisplay ? "Pick a display" : "Pick an app").tag("")
                    ForEach(names, id: \.self) { Text($0).tag($0) }
                }
            }
            .labelsHidden()
            .frame(width: 216)
            // Reloads when the scope changes too, since the row itself stays in place when going from display to window.
            .task(id: controller.selectedScopeID) { await controller.refreshWindowChoices() }
            .refreshesWhenSeen { apps = await RunningApps.names() }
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
                            Task { await controller.toggleMasterCapability(cap.id) }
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
                ScreenLookTactileButton(
                    title: "Add access",
                    symbol: "plus",
                    variant: .secondary,
                    accessibilityLabelText: "Add custom access"
                ) {
                    withAnimation(Theme.Motion.snappy) {
                        controller.isAddingActor.toggle()
                    }
                }
            }

            if controller.isAddingActor {
                ScreenOpener.open("screen:xdive/add-access-editor") { addActorFormRow }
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
                        endLabel: controller.endRuleLabel(for: rule.endRuleID),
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
                ScreenLookSegmentedControl(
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

                ScreenLookTactileButton(title: "Add", variant: .secondary) {
                    Task {
                        await controller.addActorGrant(
                            name: controller.draftActorName,
                            audienceKind: controller.draftAudienceKind,
                            endRuleID: controller.draftActorEndRuleID
                        )
                    }
                }
                .disabled(!canAdd)

                ScreenLookTactileButton(title: "Cancel", variant: .secondary) {
                    withAnimation(Theme.Motion.snappy) {
                        controller.draftActorName = ""
                        controller.isAddingActor = false
                    }
                }
            }

            Picker("Ends", selection: $controller.draftActorEndRuleID) {
                ForEach(controller.availableEndRules) { Text($0.shortLabel).tag($0.id) }
            }
            .frame(width: 170)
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
                ScreenLookSegmentedControl(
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
                    if controller.isInFriendsRoom {
                        talkButton(.friends)
                        ScreenLookTactileButton(title: "Leave", variant: .secondary, accessibilityLabelText: "Leave the room") {
                            controller.leaveRoom()
                        }
                    } else {
                        styledInputField(
                            placeholder: "Paste a share link",
                            text: $controller.joinLinkDraft,
                            isDark: isDark,
                            onSubmit: { controller.joinSharedScreen() }
                        )

                        SettingHelpButton(LiveShareHelp.joinShared)

                        ScreenLookTactileButton(
                            title: "Join",
                            variant: .secondary,
                            accessibilityLabelText: "Join shared screen"
                        ) {
                            controller.joinSharedScreen()
                        }
                        .disabled(controller.joinLinkDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                }

                if let note = controller.joinNote {
                    Text(note)
                        .font(T.caption)
                        .foregroundStyle(P.ink2)
                }
                if let err = controller.joinError {
                    Text(err)
                        .font(T.caption)
                        .foregroundStyle(P.cutaway)
                }
            }
        .padding(.horizontal, SettingsMetrics.rowHorizontalPadding)
            .padding(.vertical, SettingsMetrics.rowVerticalPadding)
            if controller.isInFriendsRoom { alsoShareRows(.friends) }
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
                        ScreenLookTactileButton(
                            title: "Test route",
                            variant: .secondary,
                            accessibilityLabelText: "Test connection route"
                        ) {
                            Task { await controller.testSelectedRoute() }
                        }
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
                    Text(endLabel)
                        .font(.system(size: 11, weight: .regular))
                        .foregroundStyle(P.ink3)
                        .lineLimit(1)
                }

                Spacer(minLength: 8)

                if rule.joinURL != nil && allowCopy {
                    ScreenLookTactileButton(title: copied ? "Copied" : "Copy link", variant: .secondary, action: onCopyLink)
                }

                ScreenLookTactileButton(title: "Stop", variant: .destructive, action: onStop)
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
        VStack(spacing: Theme.Space.s12) {
            if let code = ShareQRCodeGenerator.makeNSImage(from: link, pixelSize: 220) {
                Image(nsImage: code)
                    .interpolation(.none)
                    .resizable()
                    .scaledToFit()
                    .frame(width: 200, height: 200)
                    .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.button, style: .continuous))
                    .accessibilityLabel("QR code")
                Text("Scan to join").font(T.headline).foregroundStyle(P.ink)
            }
        }
        .padding(Theme.Space.s16)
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
                XdiveMark(size: 28)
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
                        ForEach(apps.keeping(state.privateApp), id: \.self) { Text($0).tag($0) }
                    }
                    .labelsHidden().frame(width: 200)
                    .accessibilityLabel("App to share in Private mode")
                }
                .padding(.bottom, 12)
            } else {
                Text(Disclosure.privateModeHint).font(T.callout).foregroundStyle(P.ink2).padding(.bottom, 12)
            }
            HStack(spacing: 10) {
                ScreenLookTactileButton(title: "I understand", variant: .primary) {
                    state.acceptDisclosure()
                    done()
                }
                .disabled(state.captureMode == .app && state.sharedApp == nil)
                ScreenLookTactileButton(
                    title: state.captureMode == .screen ? "Use Private mode instead" : "Share the whole screen",
                    variant: .secondary
                ) {
                    state.captureMode = state.captureMode == .screen ? .app : .screen
                }
            }
            Spacer(minLength: 0)
        }
        .padding(28)
        .frame(width: 480, height: 250, alignment: .topLeading)
        .background(P.surface)
        .task { apps = await RunningApps.names() }
    }
}
