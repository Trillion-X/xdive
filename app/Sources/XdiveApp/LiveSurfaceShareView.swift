import AppKit
import AVFoundation
import Combine
import ScreenLookMacChrome
import SwiftUI
import TrillionScreens
import XdiveClient
import XdiveCore
import struct XdiveRoomKit.RoomFragmentLink
import class XdiveRoomKit.RoomItemReporter
import struct XdiveRoomKit.SharedSurface

// MARK: - Who is let in

/// Somebody with a link of their own: a person, an AI or a group, all the same. Everyone sees the same shared screen.
/// `capabilities` and `endRuleID` come from `sharing-grants-schema.json`.
struct ActorShareGrant: Identifiable, Equatable, Sendable {
    var id: String { principal }
    var principal: String
    var displayName: String
    var provider: String?
    var capabilities: Set<String>
    var endRuleID: String
    var joinURL: String?
}

// MARK: - Live Controller (Global Live Share + `tools/share-live-screens-and-surfaces` Universal Access Model)

/// A screen or window of this Mac that can be shown in a room beside the first one.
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

    static let loopbackRefusalCopy = "Nobody can open the link yet. Check your internet, then try again."
    static let membersOnlyCopy = "This link works only on this Mac. To invite friends elsewhere, sign in with ethös or use your own server."
    private var roomPassNeeded = false
    static let ownServerKey = "shareOwnServer"
    static let globalLiveCopy = "Anyone with the link can join"
    static let lanOnlyCopy = "Only people on your Wi-Fi can open the link"

    /// Everybody with the link, in place of one person's id.
    static let everybody = "link"

    let policyRegistry: SharingPolicyRegistry
    let videoSender: RoomVideoSender
    let ethosAuth: EthosAuthController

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
    /// Plain-language status shown on the default surface (zero networking jargon).
    @Published var plainReachStatus: String = LiveSurfaceShareController.globalLiveCopy
    /// The person's own server for share links, kept on this Mac. Empty: members use ethös.
    @Published var ownServer: String {
        didSet {
            guard ownServer != oldValue else { return }
            defaults.set(ownServer, forKey: Self.ownServerKey)
            serverNote = nil
        }
    }
    /// What that server said when it was asked.
    @Published private(set) var serverNote: (words: String, isProblem: Bool)?
    @Published var isStreamingMedia: Bool = false
    @Published private(set) var hostSound: RoomVideoSender.ComputerSound = .off
    @Published private(set) var guestSound: RoomVideoSender.ComputerSound = .off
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
    /// Those with a link of their own.
    @Published var actorGrants: [ActorShareGrant] = []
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
    /// What didn't work about somebody's access. What did can be seen in the list.
    @Published private(set) var accessNote: String?
    /// When the link stops working by itself.
    @Published private(set) var endsAt: Date?
    @Published var joinError: String?
    /// This Mac is in somebody else's room.
    @Published private(set) var isInFriendsRoom = false
    /// Where joining stands, beside the box the link was pasted in.
    @Published private(set) var joinNote: String?
    private let guestRoom: RoomVideoSender
    /// The friend's room hears this Mac's microphone.
    @Published private(set) var isTalking = false { didSet { appState?.isHeardInRoom = isTalking } }
    /// This Mac's own screen in a friend's room, by surface id.
    @Published private(set) var sharedInRoom: String?
    /// The share that is starting there. It can take a few seconds: a second press starts nothing more, and leaving the room ends it.
    @Published private(set) var startingInRoom: UUID?
    /// The room of this Mac, and the friend's room it is in.
    var engines: [RoomVideoSender] { [videoSender, guestRoom] }
    /// Incoming friend control request awaiting host decision (H12 BiometricGate + H13 30s stranger cooldown).
    @Published private(set) var pendingControlRequest: HostControlRequest? { didSet { approvalRevision &+= 1 } }
    /// Active friend currently approved to control this host's screen through ONE Door (H4/H6).
    @Published private(set) var activeGuestController: ActiveGuestController?
    /// Screens to republish when the guest's room changes a control receipt or approval.
    private var latestGuestScreens: [RoomScreen] = []
    private let biometricGate: BiometricGate
    private let controlDoor: HostControlDoor
    private let controlSurface: @MainActor (String, String) -> HostControlDoor.Surface?
    private let waitForControlExpiry: @MainActor (Duration) async -> Void
    private var approvalRevision: UInt64 = 0
    private var approvingControl = false
    private var controlScreenLocked = false
    private var isControlLocked: Bool { controlScreenLocked || appState?.isBehindTheLock == true }
    private var controlExpiry: Task<Void, Never>?
    private var controlRevocation: Task<Void, Never>?
    private static let knownControlPeerKeysKey = "xdive.knownControlPeerKeys.v1"
    private let mayHearMe: @MainActor () async -> Bool
    private let openWindows: @MainActor () async -> [ActorSurfaceWindowCandidate]
    private let openApps: @MainActor () async -> ScreenKeepOutSnapshot

    func clearJoinError() {
        if joinError != nil {
            joinError = nil
        }
    }

    private weak var appState: AppState?
    private let customTransport: Transport?
    private let defaults: UserDefaults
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
    /// What this Mac shows in its own room beside the first screen, and what it could add.
    @Published private(set) var alsoShared: [AlsoShared] = []
    @Published private(set) var moreToShare: [MoreToShare] = []
    @Published private(set) var alsoShareNote: String?
    private var endTimer: Task<Void, Never>?
    /// What the waiting link was made for.
    private var linkChoices: [String] = []
    private var choices: [String] {
        [selectedScopeID, selectedScopeTarget, selectedEndRuleID, ownServer] + masterCapabilities.sorted()
    }

    init(
        appState: AppState? = nil,
        ethosAuth: EthosAuthController? = nil,
        policyRegistry: SharingPolicyRegistry = .shared,
        videoSender: RoomVideoSender? = nil,
        guestRoom: RoomVideoSender? = nil,
        biometricGate: BiometricGate? = nil,
        controlDoor: HostControlDoor = .shared,
        controlSurface: (@MainActor (String, String) -> HostControlDoor.Surface?)? = nil,
        waitForControlExpiry: @escaping @MainActor (Duration) async -> Void = { try? await Task.sleep(for: $0) },
        mayHearMe: @escaping @MainActor () async -> Bool = { await AVCaptureDevice.requestAccess(for: .audio) },
        openWindows: @escaping @MainActor () async -> [ActorSurfaceWindowCandidate] = { await ScreenCaptureKitSurfaceBackend.shared.listWindowCandidates() },
        openApps: @escaping @MainActor () async -> ScreenKeepOutSnapshot = { await ScreenCaptureKitSurfaceBackend.shared.keepOutCatalog() },
        transport: Transport? = nil,
        defaults: UserDefaults = .standard,
        openURL: @escaping URLOpener = { NSWorkspace.shared.open($0) }
    ) {
        self.appState = appState
        self.defaults = defaults
        self.biometricGate = biometricGate ?? appState?.biometricGate ?? BiometricGate()
        self.controlDoor = controlDoor
        self.waitForControlExpiry = waitForControlExpiry
        self.ethosAuth = ethosAuth ?? appState?.ethosAuth ?? EthosAuthController(defaults: defaults)
        self.ownServer = defaults.string(forKey: Self.ownServerKey) ?? ""
        self.policyRegistry = policyRegistry
        self.guestRoom = guestRoom ?? RoomVideoSender(
            guestKeys: FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".xdive/room-guest-keys"))
        self.mayHearMe = mayHearMe
        (self.openWindows, self.openApps) = (openWindows, openApps)
        self.videoSender = videoSender ?? RoomVideoSender(
            personKeyFile: FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".xdive/room-person-key.json"))
        let sender = self.videoSender
        self.controlSurface = controlSurface ?? { roomID, surfaceID in sender.controlSurface(in: roomID, surfaceID: surfaceID) }
        // Every sender gets the room's bitrate ceiling, so nothing runs at WebRTC's default.
        self.videoSender.maxBitrateBps = policyRegistry.videoMaxBitrateBps
        self.customTransport = transport
        self.openURL = openURL
        self.masterCapabilities = policyRegistry.defaultCapabilityIDs
        self.selectedScopeID = policyRegistry.scopes.first?.id ?? "entire_screen"
        self.selectedEndRuleID = policyRegistry.endRules.first?.id ?? "never"
        self.videoSender.onComputerSound = { [weak self] in self?.soundChanged($0, guest: false) }
        self.guestRoom.onComputerSound = { [weak self] in self?.soundChanged($0, guest: true) }
        // Room messages and surface updates go to the service through the same call as every other operation.
        self.videoSender.service = { [weak self] payload in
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
        // Host-approved friend control input arrives strictly through ONE Door (`room.control.input`, H4/H6).
        ClientSession.roomControlInput = { [weak self] frame in
            guard let self, frame.room_id == self.roomID else { return }
            if self.isControlLocked { self.stopGuestControl(); return }
            if self.activeGuestController?.isExpired() == true { self.stopGuestControl(reason: "expired"); return }
            _ = self.controlDoor.execute(frame)
        }
        // Global `Esc×2` (`KillSwitch.killAll`) revokes active guest control instantaneously (H6).
        ClientSession.onGlobalControlStop = { [weak self] in
            guard let self, self.activeGuestController != nil || self.pendingControlRequest != nil else { return }
            self.stopGuestControl()
        }
        self.videoSender.onControlRequest = { [weak self] roomID, actorID, displayName, peerKey, surfaceID in
            self?.receiveControlRequest(roomID: roomID, actorID: actorID, displayName: displayName, peerKey: peerKey, surfaceID: surfaceID)
        }
        self.videoSender.onControlCancel = { [weak self] roomID, actorID in
            guard let self, self.pendingControlRequest?.roomID == roomID, self.pendingControlRequest?.actorID == actorID else { return }
            self.pendingControlRequest = nil
        }
        self.videoSender.onControlHandback = { [weak self] roomID, actorID in
            self?.controlInterrupted(in: roomID, actorID: actorID)
        }
        self.videoSender.onControlPeerLost = { [weak self] roomID, actorID in
            self?.controlInterrupted(in: roomID, actorID: actorID)
        }
        self.videoSender.onControlSurfaceEnded = { [weak self] roomID, surfaceID in
            self?.controlInterrupted(in: roomID, surfaceID: surfaceID)
        }
        self.videoSender.onControlRoomInterrupted = { [weak self] roomID in
            self?.controlInterrupted(in: roomID)
        }
        self.ethosAuth.onSignedIn = { [weak self] actor, pass in
            guard let self, !self.isBusy, !self.isSharing, self.roomID == nil, self.canStart else { return }
            // A room can outlive this controller. Checking it must not change it.
            guard let room = try? await self.send(["op": "surface_list", "status_only": true]),
                  room["ok"] as? Bool != false, room["active"] as? Bool != true, room["room_id"] as? String == nil,
                  !self.isSharing, self.roomID == nil, !Task.isCancelled else { return }
            await self.startSharing(linkOnly: true, signIn: (actor, pass))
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

    /// Their own server's address, or nil when members use ethös.
    private var ownAddress: String? {
        let typed = ownServer.trimmingCharacters(in: .whitespacesAndNewlines)
        return typed.isEmpty ? nil : typed.contains("://") ? typed : "https://\(typed)"
    }

    var usesOwnServer: Bool { ownAddress != nil }

    private var ownName: String? { ownAddress.map { URL(string: $0)?.host ?? $0 } }

    /// Why nobody can open the link. When somebody's own server doesn't answer, no other takes its place.
    var refusal: String {
        if roomPassNeeded || (!usesOwnServer && ethosAuth.prefersLocalFallback) {
            if ethosAuth.membership.isConfirmedMember { return "This link works only on this Mac. Try again to invite friends elsewhere." }
            return Self.membersOnlyCopy
        }
        return ownName.map { "\($0) doesn't answer. Check the address of your server, then try again." } ?? Self.loopbackRefusalCopy
    }

    /// Asks their own server whether it's there.
    func askOwnServer() async {
        guard let ownAddress, let ownName else { return }
        let reply = try? await send(["op": "surface_routes", "custom_origin": ownAddress, "force_probe": true])
        guard ownAddress == self.ownAddress else { return } // typed on meanwhile
        serverNote = switch (reply?["reach_scope"] as? String).map({ $0 != "loopback" }) {
        case true?: ("\(ownName) answers.", false)
        case false?: ("\(ownName) doesn't answer. Check the address.", true)
        case nil: ("Couldn't ask \(ownName). Make sure xdive is connected.", true)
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
    var availableScopes: [SharingScopeDefinition] { policyRegistry.scopes }

    var availableEndRules: [SharingEndRuleDefinition] { policyRegistry.endRules }

    /// False while an app or display still has to be picked.
    var canStart: Bool { !activeScopeDefinition.needsTarget || !selectedScopeTarget.isEmpty }

    var activeScopeDefinition: SharingScopeDefinition {
        availableScopes.first(where: { $0.id == selectedScopeID })
            ?? availableScopes.first
            ?? SharingScopeDefinition(id: "entire_screen", surfaceKind: "display", label: "Main screen", shortLabel: "Main screen", needsTarget: false)
    }

    var activeEndRuleDefinition: SharingEndRuleDefinition {
        availableEndRules.first(where: { $0.id == selectedEndRuleID })
            ?? availableEndRules.first
            ?? SharingEndRuleDefinition(id: "never", label: "Until I stop", shortLabel: "No end")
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
        return selectedScopeTarget.isEmpty ? "Your screen" : selectedScopeTarget
    }

    var availableDisplayNames: [String] {
        let names = NSScreen.screens.map(\.localizedName).filter { !$0.isEmpty }
        return names.isEmpty ? ["Main screen"] : names
    }

    /// How long somebody's own link works, if it ends by itself.
    func howLong(_ grant: ActorShareGrant) -> String? {
        availableEndRules.first { $0.id == grant.endRuleID && $0.ttlSeconds != nil }.map { "For \($0.shortLabel)" }
    }

    /// Who can join, and until when if a time was picked.
    var liveStatus: String {
        guard reachScope == "global", activeEndRuleDefinition.ttlSeconds != nil, let endsAt else { return plainReachStatus }
        return "\(plainReachStatus) until \(endsAt.formatted(date: .omitted, time: .shortened))"
    }

    /// What is kept out of the picture, by name.
    var keptOutNames: [String] {
        keepOutRows.flatMap { app in
            isKeptOut(app) ? [app.name] : app.windows.filter { keptOutWindowIDs.contains($0.windowID) }.map { $0.title.isEmpty ? app.name : $0.title }
        }
    }

    private var hostActorID: String {
        let name = appState?.activeProfileName.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let slug = name
            .lowercased()
            .replacingOccurrences(of: "[^a-z0-9]+", with: "-", options: .regularExpression)
            .trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        return slug.isEmpty ? "host" : slug
    }

    /// The sanitized host actor id sent to both ethös (`/api/room-pass`) and the room server (`POST /rooms`).
    var ethosHostActorID: String {
        EthosMemberAuth.validHostActor(hostActorID)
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
        activeScopeDefinition.surfaceKind == "display" || alsoShared.contains { $0.what.scopeID == "display" }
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
        stopComputerSound()  // A new exclusion must apply before another frame can leave.
        guestRoom.setKeepOut(keepOutInputs)
        guard isSharing, keepsOutOfWholeScreen else { return }
        videoSender.setKeepOut(keepOutInputs)
    }

    func refreshKeepOutRows() async {
        openKeepOut = await openApps()
    }

    /// What everybody with the link may do, or one person.
    func capabilities(of principal: String) -> Set<String>? {
        principal == Self.everybody ? masterCapabilities : actorGrants.first { $0.principal == principal }?.capabilities
    }

    private func set(_ capabilities: Set<String>, for principal: String) {
        if principal == Self.everybody { return masterCapabilities = capabilities }
        guard let nth = actorGrants.firstIndex(where: { $0.principal == principal }) else { return }
        actorGrants[nth].capabilities = capabilities
    }

    /// Somebody may do this, and everything that is less than it.
    func allow(_ capabilityID: String, for principal: String) async {
        let wanted = policyRegistry.capabilityIDs(upTo: capabilityID)
        guard let before = capabilities(of: principal), before != wanted else { return }
        set(wanted, for: principal)
        guard isSharing, await !changeAccess(of: principal, to: wanted) else { return }
        set(before, for: principal)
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
        accessNote = changed ? nil : "Couldn't change that. Try again."
        return changed
    }

    @discardableResult
    func addActorGrant(
        name rawName: String,
        endRuleID: String? = nil,
        capabilities: Set<String>? = nil
    ) async -> ActorShareGrant? {
        let display = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !display.isEmpty else { return nil }
        let slug = display
            .lowercased()
            .replacingOccurrences(of: "[^a-z0-9]+", with: "-", options: .regularExpression)
            .trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        let principal = "actor:\(slug.isEmpty ? UUID().uuidString.prefix(6).lowercased() : slug)"
        let resolvedEndRule = endRuleID ?? selectedEndRuleID
        let resolvedCaps = capabilities ?? masterCapabilities

        var rule = ActorShareGrant(
            principal: principal,
            displayName: display,
            provider: nil,
            capabilities: resolvedCaps,
            endRuleID: resolvedEndRule,
            joinURL: nil
        )

        if isSharing {
            guard let link = await invite(rule) else {
                accessNote = "Couldn't add \(display). Try again."
                return nil
            }
            rule.joinURL = link
        }

        actorGrants.removeAll { $0.principal == rule.principal }
        actorGrants.append(rule)
        draftActorName = ""
        accessNote = nil
        return rule
    }

    /// Ends one person's access. They stay listed when the sharing server did not confirm it.
    func stopActorGrant(_ principal: String) async {
        guard let rule = actorGrants.first(where: { $0.principal == principal }) else { return }
        if isSharing {
            let request = ["op": "share_revoke", "target_type": "surface-room", "actor_id": principal]
            guard let reply = try? await send(request), reply["ok"] as? Bool == true else {
                accessNote = "\(rule.displayName) still has access. Try again, or stop sharing."
                return
            }
        }
        actorGrants.removeAll { $0.principal == principal }
        accessNote = nil
    }

    /// Makes a person's own link, or returns nil when that failed.
    private func invite(_ rule: ActorShareGrant) async -> String? {
        var request: [String: Any] = [
            "op": "surface_join",
            "actor_id": rule.principal,
            "actor_kind": "actor",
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
            if let ownAddress { payload["custom_origin"] = ownAddress }
            else if ethosAuth.prefersLocalFallback { payload["preferred_route_id"] = "loopback_this_mac_only" }
            let reply = try await send(payload)
            isOffline = false
            applyListState(reply)
        } catch {
            isOffline = true
        }
    }

    /// Ensures a live room invite link is available with minimal latency:
    /// reuses any already-active service room first (`surface_list`), and only
    /// makes a new one (`surface_share`) when none is active. The screen is not sent until `linkHandedOut()`.
    @discardableResult
    func ensureShareLink() async -> Bool {
        let outOfDate = isLinkOnly && linkChoices != choices
        if !outOfDate {
            guard !isBusy else { return isSharing }
            await refresh()
            if isSharing { return !isLoopbackRefused && shareLink?.isEmpty == false }
        }
        guard await startSharing(linkOnly: true) else { return false }
        return !isLoopbackRefused && shareLink?.isEmpty == false
    }

    /// The link is with somebody: what they share can be seen.
    var isSeen: Bool { isSharing && !isLinkOnly }

    /// What somebody with the link sees, said before it's handed out and as long as it's shared.
    var whatTheLinkShows: String { Self.whatTheLinkShows(scope: selectedScopeID, app: friendFacingTarget, isSeen: isSeen) }

    static func whatTheLinkShows(scope: String, app: String?, isSeen: Bool) -> String {
        let what = scope == "window" ? app.map { "one window of \($0)" } ?? "the window you picked" : scope == "display" ? "the screen you picked" : "your whole main screen"
        return isSeen ? "Whoever has the link sees \(what) now." : "Whoever gets the link sees \(what)."
    }

    /// Someone may open the link now, so the screen is sent from here on.
    func linkHandedOut() {
        guard isLinkOnly, !isLoopbackRefused else { return }
        isLinkOnly = false
        Task { await startMediaProducerIfReady() }
    }

    @discardableResult
    func startSharing(forceProbe: Bool = false, linkOnly: Bool = false,
                      signIn: (actor: String, pass: EthosRoomPass?)? = nil) async -> Bool {
        guard !isBusy else { return false }
        guard canStart else {
            statusNote = "Pick what to share first."
            return false
        }
        isBusy = true
        (statusNote, accessNote) = (nil, nil)
        defer { isBusy = false }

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
        let actor = signIn?.actor ?? ethosHostActorID
        var payload: [String: Any] = [
            "op": "surface_share",
            "host_actor": actor,
            "peer_actor": "link",
            "peer_acl": aclMode,
            "surfaces": [surfaceSpec],
            "ttl_seconds": seconds(for: selectedEndRuleID),
        ]
        if forceProbe {
            payload["force_probe"] = true
        }
        if let ownAddress {
            payload["custom_origin"] = ownAddress
        } else if signIn != nil || ethosAuth.hasSavedCredentials || ethosAuth.prefersLocalFallback {
            var pass = signIn?.pass
            if signIn == nil && ethosAuth.hasSavedCredentials {
                pass = await ethosAuth.requestRoomPass(hostActor: actor)
            }
            if let pass {
                payload["signal_url"] = pass.server
                payload["room_pass"] = pass.pass
            } else if ethosAuth.prefersLocalFallback {
                payload["preferred_route_id"] = "loopback_this_mac_only"
            } else {
                statusNote = ethosAuth.state.inviteLine
                return false
            }
        }
        guard !Task.isCancelled else { return false }
        if signIn != nil {
            guard !isSharing, roomID == nil else { return false }
        } else if isLinkOnly, let roomID {
            _ = try? await send(["op": "surface_stop", "room_id": roomID])
        }
        do {
            let reply = try await send(payload)
            isOffline = false
            activeSurfaceID = (surfaceSpec["surface_id"] as? String) ?? "surf-main-display"
            activeSurfaceSpec = surfaceSpec
            applyShareReply(reply)
            isLinkOnly = linkOnly && isSharing
            linkChoices = madeFor
            let grantsToSync = actorGrants
            Task { @MainActor [weak self] in
                guard let self else { return }
                for rule in grantsToSync where await self.invite(rule) == nil {
                    self.accessNote = "Couldn't make a link for \(rule.displayName)."
                }
                if !self.isLinkOnly { await self.startMediaProducerIfReady() }
            }
            return isSharing
        } catch {
            isOffline = true
            statusNote = AppState.noService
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

    private var isStopping = false

    @discardableResult
    func stopSharing() async -> Bool {
        isStopping = true  // from here on nothing begins to be sent, whatever is still on its way
        defer { isStopping = false }
        stopGuestControl()
        videoSender.stop()
        while isBusy { try? await Task.sleep(for: .milliseconds(20)) }
        isBusy = true
        defer { isBusy = false }

        endTimer?.cancel()
        // Nothing more leaves from this computer's cursors, and friends' cursors go from this screen.
        appState?.overlay.lookHere.nameForFriends = nil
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
        (alsoShared, moreToShare, alsoShareNote) = ([], [], nil)
        isStreamingMedia = false
        activeSignalOrigin = nil
        activeHostToken = nil
        activeE2EEKey = nil

        do {
            let reply = try await send(["op": "surface_stop"])
            guard reply["ok"] as? Bool != false else { throw CancellationError() }
            isSharing = false
            isLinkOnly = false
            roomID = nil
            hostURL = nil
            shareLink = nil
            reachScope = "global"
            roomPassNeeded = false
            allowDefaultCopyLink = true
            plainReachStatus = Self.globalLiveCopy
            for idx in actorGrants.indices {
                actorGrants[idx].joinURL = nil
            }
            copiedTargetID = nil
            (statusNote, accessNote, endsAt) = (nil, nil, nil)
            return true
        } catch {
            statusNote = Self.stillOpen
            return false
        }
    }

    private func startMediaProducerIfReady() async {
        guard isSharing, !isStopping,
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
        guard mayBeSeen() else { return await endSharing(Self.notYet) }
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
        if started { connectCursors(roomID: roomID) }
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
        let port = LiveCursorRoomPort(cursors: cursors, you: hostActorID, peerName: { [weak self] id in self?.videoSender.displayName(of: id) })
        port.connectShare(reporter)
        appState?.overlay.lookHere.nameForFriends = { [weak self] in
            self?.videoSender.hasCompany == true ? self?.appState?.overlay.things.yours()?.name : nil
        }
        itemReporter = reporter
        cursorPort = port
    }

    // MARK: - More than one screen

    /// The displays and windows that are open now and not shown in the room yet.
    func refreshMoreToShare() async {
        let first = selectedScopeID == "entire_screen" ? NSScreen.screens.first?.localizedName ?? "" : selectedScopeTarget
        let shown = Set(alsoShared.map(\.what.id) + [(selectedScopeID == "window" ? "window:" : "display:") + first])
        let displays = availableDisplayNames.map { MoreToShare(scopeID: "display", target: $0, name: $0, title: $0) }
        let windows = await openWindows()
            .filter { RoomWindowChoice.isShareable($0, ownBundleID: Bundle.main.bundleIdentifier) }
            .map { window in
                MoreToShare(scopeID: "window", target: String(window.windowID),
                            name: window.title.isEmpty ? window.appName : "\(window.appName): \(window.title)", title: window.appName)
            }
        guard isLive else { return }
        moreToShare = (displays + windows).filter { !shown.contains($0.id) }
    }

    func alsoShare(_ what: MoreToShare) async {
        guard isLive, !alsoShared.contains(where: { $0.what == what }) else { return }
        let id = await videoSender.share(
            scopeID: what.scopeID, scopeTarget: what.target, title: what.title,
            keepOut: what.scopeID == "display" ? keepOutInputs : ScreenKeepOutInputs()
        ) { [weak self] why in
            guard let self else { return }
            alsoShared.removeAll { $0.what == what }
            alsoShareNote = Self.ended(what.name, why)
        }
        // Stopped while it was starting: the engine has let go of it already.
        guard isLive else { return }
        if let id { alsoShared.append(AlsoShared(surfaceID: id, what: what)) }
        alsoShareNote = id == nil ? missing ?? "\(what.name) couldn't be shared. Is it still open?" : nil
        await refreshMoreToShare()
    }

    private static func ended(_ name: String, _ why: String) -> String {
        switch why {
        case RoomVideoSender.noPicture: "macOS gives no picture of \(name), so it isn't shared any more. Check that it's on, then share it again."
        case ScreenCaptureKitSurfaceBackend.stoppedInMacOS: "\(name) isn't shared any more, because you stopped it in macOS."
        default: "\(name) closed, so it isn't shared any more."
        }
    }

    func stopAlsoSharing(_ shared: AlsoShared) async {
        videoSender.stopSharing(shared.surfaceID)
        alsoShared.removeAll { $0 == shared }
        alsoShareNote = nil
        await refreshMoreToShare()
    }

    /// The person took back their yes to being seen: this screen ends here and in a friend's room. The friend's screen stays.
    func stopShowingThisScreen() async {
        stopGuestControl()
        videoSender.stop()  // at once, also while a share is still starting
        guestRoom.stopSharing()
        sharedInRoom = nil
        await endSharing(Self.nobodySees)
    }

    /// Nobody sees this screen without the person's yes. When it's missing they are asked for it, and nothing goes out.
    private func mayBeSeen() -> Bool {
        if saidYes { return true }
        appState?.askForDisclosure()
        return false
    }

    private var saidYes: Bool { appState.map { $0.consent.accepted != nil } ?? true }

    private static let notYet = "Nothing was shared yet. Say yes first, then share again."
    private static let nobodySees = "Sharing stopped, because nobody can see your screen now."

    private static let stillOpen = "Nothing is being sent, but the link is still open. Press Stop once more."

    /// Stops a share the person did not stop, and says why.
    private func endSharing(_ why: String) async {
        guard isSharing else { return }
        statusNote = await stopSharing() ? why : Self.stillOpen
    }

    /// The relay's passes run out at this time; stop here too, so the screen says so.
    private func stopWhenItEnds(_ reply: [String: Any]) {
        endTimer?.cancel()
        guard isSharing, let ends = (reply["ends_at_ms"] as? NSNumber)?.doubleValue else { return endsAt = nil }
        endsAt = Date(timeIntervalSince1970: ends / 1000)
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
        if isLoopbackRefused && !allowLoopbackOptIn {
            statusNote = refusal
            return false
        }
        guard let link, !link.isEmpty else { return false }
        if !allowLoopbackOptIn && Self.classifyLinkReachScope(link) == "loopback" {
            statusNote = refusal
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
            joinError = "That isn't a link to a shared screen."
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
            joinNote = "It's open in your browser."
        } else {
            joinError = "That link didn't open. Try again."
        }
        return opened
    }

    // MARK: - Wave 2 Host Control Approval (`BiometricGate` + 30s Stranger Cooldown + `Esc×2` Stop)

    private func knownControlPeerKeys() -> Set<String> {
        Set(defaults.stringArray(forKey: Self.knownControlPeerKeysKey) ?? [])
    }

    private func rememberControlPeerKey(_ key: String?) {
        guard let key, !key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        var known = knownControlPeerKeys()
        known.insert(key)
        defaults.set(Array(known).sorted(), forKey: Self.knownControlPeerKeysKey)
    }

    /// Receives a friend's request to control this host's screen. Never grants control automatically;
    /// unseen peer keys trigger the mandatory 30-second stranger cooldown (H13).
    func receiveControlRequest(
        roomID: String,
        actorID: String,
        displayName: String,
        peerKey: String?,
        surfaceID: String,
        now: Date = Date()
    ) {
        guard !isStopping, !isControlLocked, controlSurface(roomID, surfaceID) != nil else { return }
        // One request comes over the room and over the direct line. The second one mustn't take back a yes that is under way.
        if let now = pendingControlRequest, now.roomID == roomID, now.actorID == actorID, now.surfaceID == surfaceID, now.peerKey == peerKey { return }
        let isKnown = peerKey.map { !$0.isEmpty && knownControlPeerKeys().contains($0) } ?? false
        pendingControlRequest = HostControlRequest(
            roomID: roomID,
            actorID: actorID,
            displayName: displayName,
            peerKey: peerKey,
            surfaceID: surfaceID,
            requestedAt: now,
            isStranger: !isKnown
        )
    }

    @discardableResult
    func approvePendingControlRequest(now: Date = Date()) async -> Bool {
        guard !approvingControl, let request = pendingControlRequest, request.canApprove(at: now),
              let surface = controlSurface(request.roomID, request.surfaceID) else { return false }
        let revision = approvalRevision
        func stillCurrent() -> Bool {
            revision == approvalRevision && !Task.isCancelled && !isStopping && !isControlLocked
                && controlSurface(request.roomID, request.surfaceID) == surface
        }
        guard stillCurrent() else { return false }
        approvingControl = true
        defer { approvingControl = false }

        let verified = await biometricGate.verify(reason: HostControlSafety.biometricReason(for: request.displayName))
        guard stillCurrent(), verified else { return false }

        endActiveGuestControl()
        if let controlRevocation {
            await controlRevocation.value
            guard stillCurrent() else { return false }
        }

        let reply = try? await send([
            "op": "surface_acl",
            "room_id": request.roomID,
            "actor_id": request.actorID,
            "acl_mode": "control",
            "approve_control": true,
            "biometric_verified": true,
            "approval_ttl_seconds": 900,
            "surface_id": request.surfaceID,
        ])
        let current = stillCurrent()
        let expiresAt = ((reply?["control_approval"] as? [String: Any])?["expires_at"] as? NSNumber)
            .map { Date(timeIntervalSince1970: $0.doubleValue / 1000) }
        guard current, reply?["ok"] as? Bool == true,
              let generation = (reply?["stop_generation"] as? NSNumber)?.uint64Value,
              let expiresAt, expiresAt > Date() else {
            if current { accessNote = "Couldn't allow control right now. Try again." }
            // A lost reply can also mean the approval was recorded.
            await revokeControl(in: request.roomID, actorID: request.actorID).value
            return false
        }

        rememberControlPeerKey(request.peerKey)
        let controller = ActiveGuestController(
            roomID: request.roomID,
            actorID: request.actorID,
            displayName: request.displayName,
            surfaceID: request.surfaceID,
            expiresAt: expiresAt,
            stopGeneration: generation
        )
        controlDoor.activate(controller, on: surface)
        activeGuestController = controller
        pendingControlRequest = nil
        accessNote = nil
        videoSender.notifyControlState(
            to: request.actorID,
            approved: true,
            surfaceID: request.surfaceID,
            expiresAtMs: expiresAt.timeIntervalSince1970 * 1000
        )
        controlExpiry = Task { [weak self, waitForControlExpiry] in
            await waitForControlExpiry(.seconds(max(0, expiresAt.timeIntervalSinceNow)))
            guard !Task.isCancelled, let self, self.activeGuestController == controller else { return }
            self.endActiveGuestControl(reason: "expired")
        }
        return true
    }

    func declinePendingControlRequest() {
        denyPendingControl(reason: "declined")
    }

    private func denyPendingControl(reason: String? = nil) {
        guard let request = pendingControlRequest else { return }
        pendingControlRequest = nil
        videoSender.notifyControlState(to: request.actorID, approved: false, surfaceID: request.surfaceID, reason: reason)
    }

    func guestControlScreenLocked(_ locked: Bool) {
        controlScreenLocked = locked
        if locked { stopGuestControl() }
    }

    @discardableResult
    func stopGuestControl(reason: String? = nil) -> Task<Void, Never>? {
        if pendingControlRequest != nil, activeGuestController == nil { controlDoor.stopAll() }
        denyPendingControl(reason: reason)
        return endActiveGuestControl(reason: reason)
    }

    private func controlInterrupted(in roomID: String, actorID: String? = nil, surfaceID: String? = nil) {
        if let pending = pendingControlRequest, pending.roomID == roomID,
           actorID == nil || actorID == pending.actorID, surfaceID == nil || surfaceID == pending.surfaceID {
            denyPendingControl()
        }
        if let active = activeGuestController, active.roomID == roomID,
           actorID == nil || actorID == active.actorID, surfaceID == nil || surfaceID == active.surfaceID {
            endActiveGuestControl()
        }
    }

    @discardableResult
    private func endActiveGuestControl(reason: String? = nil) -> Task<Void, Never>? {
        guard let active = activeGuestController else { return nil }
        controlDoor.stopAll()
        activeGuestController = nil
        controlExpiry?.cancel()
        controlExpiry = nil
        videoSender.notifyControlState(to: active.actorID, approved: false, surfaceID: active.surfaceID, reason: reason)
        return revokeControl(in: active.roomID, actorID: active.actorID)
    }

    private func revokeControl(in roomID: String, actorID: String) -> Task<Void, Never> {
        let previous = controlRevocation
        let task = Task { [weak self] in
            await previous?.value
            // Give a transient service or relay failure another chance to clear the guest's approval.
            for attempt in 0..<3 {
                guard let self else { return }
                if attempt > 0 { try? await Task.sleep(for: .seconds(attempt)) }
                let reply = try? await self.send(["op": "surface_control_stop", "room_id": roomID, "actor_id": actorID])
                if reply?["ok"] as? Bool == true { return }
            }
        }
        controlRevocation = task
        return task
    }

    private func publishGuestScreens(_ screens: [RoomScreen]) {
        latestGuestScreens = screens
        guard let appState else { return }
        appState.actorSurfaceHub.shared = screens.map { screen in
            let name = screen.name ?? "Your friend"
            let surfaceID = screen.surfaceID
            let resolvedControlState: String = {
                if guestRoom.approvedControlSurface == surfaceID { return "granted" }
                switch guestRoom.controlRequestReceipts[surfaceID]?.state {
                case .sending: return "sending"
                case .delivered: return "requested"
                default: return "requestable"
                }
            }()
            let view = { [guestRoom = self.guestRoom] in
                RoomPointerView(RoomScreenView(screen), others: guestRoom.others, surfaceID: surfaceID,
                                mayPoint: { guestRoom.mayPoint }, show: { guestRoom.show($0, on: screen) })
            }
            let onRequest: @MainActor () -> Void = { [weak self] in
                self?.guestRoom.requestControl(on: surfaceID)
            }
            let onCancel: @MainActor () -> Void = { [weak self] in
                self?.guestRoom.cancelControlRequest(on: surfaceID)
            }
            let onHandBack: @MainActor () -> Void = { [weak self] in
                guard let self else { return }
                self.guestRoom.handBackControl(on: surfaceID)
            }
            let sendControl: @Sendable (SurfaceInputEvent) async throws -> Void = { [guestRoom = self.guestRoom] event in
                let sent = await MainActor.run { guestRoom.sendControlInput(event, on: surfaceID) }
                if !sent {
                    throw SurfaceInputAccessError.remoteControlFailed("Waiting for \(name) to allow control")
                }
            }
            return SharedScreen(
                id: screen.id,
                name: name,
                size: screen.size ?? CGSize(width: 1600, height: 1000),
                controlState: resolvedControlState,
                onRequestControl: onRequest,
                onCancelControlRequest: onCancel,
                onHandBackControl: onHandBack,
                sendControlInput: sendControl,
                view: view
            )
        }
    }

    private func joinRoom(_ link: RoomFragmentLink) {
        var hasShown = false
        guestRoom.onControlApprovalChanged = { [weak self] approved in
            guard let self else { return }
            if approved { self.joinError = nil }
            self.publishGuestScreens(self.latestGuestScreens)
        }
        guestRoom.onControlRequestReceipt = { [weak self] receipt in
            guard let self else { return }
            switch receipt.state {
            case .sending:
                self.joinError = nil
            case .failed, .declined, .expired:
                if let reason = receipt.reason { self.joinError = reason }
            default:
                break
            }
            self.publishGuestScreens(self.latestGuestScreens)
        }
        guestRoom.onScreens = { [weak self] screens in
            guard let self, let appState else { return }
            self.publishGuestScreens(screens)
            guard !hasShown, !screens.isEmpty else { return }
            hasShown = true
            joinNote = "You're in the room."
            appState.onOpenSurfaceViewer?([])
        }
        guestRoom.onTalking = { [weak self] _ in self?.refreshTalking() }
        guestRoom.onWrongHost = { [weak self] in
            self?.leaveRoom()
            self?.joinError = "This isn't the person your link came from. Ask them for a new link."
        }
        guestRoom.join(link) { [weak self] why in
            Task { @MainActor in
                self?.leaveRoom()
                self?.joinError = why == RoomVideoSender.roomFull
                    ? "This room is full. Try again later."
                    : "That room is closed. Ask for a new link."
            }
        }
        isInFriendsRoom = true
        joinLinkDraft = ""
        joinNote = "Joining. The screen opens as soon as somebody shares one."
    }

    private func soundChanged(_ sound: RoomVideoSender.ComputerSound, guest: Bool) {
        if guest { guestSound = sound } else { hostSound = sound }
        appState?.sharingComputerSound = guestSound.active || hostSound.active
    }

    private var startingSound: Task<Void, Never>?

    func computerSoundPressed(_ displayed: RoomVideoSender.ComputerSound, guest: Bool) {
        let room = guest ? guestRoom : videoSender
        if displayed.active {
            startingSound?.cancel()
            room.stopComputerAudio()
            return
        }
        guard !displayed.closing, room.computerSound == displayed else { return }
        startingSound = Task { @MainActor [weak self] in
            guard !Task.isCancelled, let self, room.computerSound == displayed,
                  guest ? isInFriendsRoom : isLive, appState?.isBehindTheLock != true, mayBeSeen() else { return }
            let other = guest ? videoSender : guestRoom
            guard !other.computerSound.active, !other.computerSound.closing else { return }
            await room.startComputerAudio(excluding: keepOutInputs)
        }
    }

    func stopComputerSound() {
        startingSound?.cancel()
        startingSound = nil
        for room in engines { room.stopComputerAudio() }
    }

    /// Talk, or stop talking. macOS asks for the microphone the first time.
    func toggleTalking() async {
        guard isInFriendsRoom else { return }
        if guestRoom.isTalking {
            guestRoom.setTalking(false)
            refreshTalking()
        } else {
            await talkInRoom(host: false)
        }
    }

    func talkInRoom(host: Bool) async {
        let room = host ? videoSender : guestRoom
        guard room.isRunning, !room.isTalking else { return }
        guard await mayHearMe() else {
            joinError = "xdive can't use your microphone. Turn it on in System Settings > Privacy & Security > Microphone."
            return
        }
        let isReady = await room.isReadySoon()
        guard room.isRunning, appState?.isBehindTheLock != true else { return }  // left meanwhile
        guard isReady else { return joinError = "The room doesn't answer. Check that you're online, then try again." }
        let other = host ? guestRoom : videoSender
        other.setTalking(false)
        room.onTalking = { [weak self] _ in self?.refreshTalking() }
        room.setTalking(true)
        refreshTalking()
        joinError = isTalking ? nil : "Your link only lets you watch and listen. Ask for one that lets you join in."
    }

    private func refreshTalking() {
        let next = guestRoom.isTalking || videoSender.isTalking
        if isTalking != next { isTalking = next }
    }

    func stopTalking() {
        guestRoom.setTalking(false)
        videoSender.setTalking(false)
        refreshTalking()
    }

    /// Shares what is chosen above in the friend's room too, or stops it. The friend's screen stays.
    func toggleSharingInRoom() async {
        guard isInFriendsRoom, startingInRoom == nil else { return }
        if let id = sharedInRoom {
            guestRoom.stopSharing(id)
            sharedInRoom = nil
            return
        }
        guard mayBeSeen() else { return joinError = Self.notYet }
        let name = ownerShareLabel, start = UUID()
        startingInRoom = start
        let id = await guestRoom.share(
            scopeID: selectedScopeID, scopeTarget: selectedScopeTarget.isEmpty ? nil : selectedScopeTarget,
            title: friendFacingTarget ?? "Screen", // never the window's own title
            keepOut: keepsOutOfWholeScreen ? keepOutInputs : ScreenKeepOutInputs()
        ) { [weak self] why in
            self?.sharedInRoom = nil
            self?.joinError = Self.ended(name, why)
        }
        guard startingInRoom == start else { return }
        startingInRoom = nil
        sharedInRoom = id
        joinError = if id != nil { nil } else if !saidYes { Self.nobodySees }
            else if !guestRoom.ready { "The room doesn't answer. Check that you're online, then share again." }
            else if guestRoom.mayPoint { whyNothing(name) }
            else { "Your link only lets you watch and listen. Ask for one that lets you join in." }
    }

    func leaveRoom() {
        guestRoom.stop()
        refreshTalking()
        (sharedInRoom, startingInRoom) = (nil, nil)
        appState?.actorSurfaceHub.shared = []
        isInFriendsRoom = false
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

    private func applyReachabilityFields(from reply: [String: Any], resolvedLink: String?) {
        let declaredScope = (reply["reach_scope"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let classifiedScope = Self.classifyLinkReachScope(resolvedLink)

        // Fail-closed: if the link itself is loopback, NEVER upgrade to global/lan
        let effectiveScope: String
        if roomPassNeeded {
            effectiveScope = "loopback"
        } else if let declaredScope, !declaredScope.isEmpty {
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
            plainReachStatus = refusal
        } else if effectiveScope == "lan" {
            plainReachStatus = Self.lanOnlyCopy
        } else {
            plainReachStatus = Self.globalLiveCopy
        }
    }

    @discardableResult
    private func applyActiveRoomFields(from reply: [String: Any]) -> [String: Any] {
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
            resolvedLink = nil
        }
        roomPassNeeded = reply["room_pass_needed"] as? Bool == true
        applyReachabilityFields(from: reply, resolvedLink: resolvedLink)
        shareLink = isLoopbackRefused ? nil : resolvedLink
        return rawInvites
    }

    private func applyShareReply(_ reply: [String: Any]) {
        if let surfaces = reply["surfaces"] as? [[String: Any]],
           let firstID = surfaces.first?["surface_id"] as? String, !firstID.isEmpty {
            activeSurfaceID = firstID
        }
        _ = applyActiveRoomFields(from: reply)
        isSharing = (roomID != nil && !(roomID?.isEmpty ?? true))
        stopWhenItEnds(reply)
    }

    private func applyListState(_ reply: [String: Any]) {
        let active = (reply["active"] as? Bool) ?? false
        isSharing = active
        if !active || reply["room_id"] as? String != roomID { isLinkOnly = false }
        stopWhenItEnds(reply)
        if active {
            let rawInvites = applyActiveRoomFields(from: reply)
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
        let title = titleOverride ?? target ?? screen?.localizedName ?? "Main screen"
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

    static func previewSample(active: Bool = true, sound: RoomVideoSender.ComputerSound = .off) -> LiveSurfaceShareController {
        let apps = ScreenKeepOutSnapshot(
            apps: [(1, "com.1password.1password", "1Password"), (2, "com.apple.Notes", "Notes"), (3, "com.apple.Safari", "Safari")].map(ScreenKeepOutApp.init),
            windows: [(21, 2, "Plan for the week"), (31, 3, "Flights to Lisbon"), (32, 3, "Your bank")].map(ScreenKeepOutWindow.init)
        )
        let ctrl = LiveSurfaceShareController(openWindows: { [] }, openApps: { apps })
        (ctrl.openKeepOut, ctrl.keptOutWindowIDs) = (apps, [32])
        ctrl.isSharing = active
        ctrl.hostSound = sound
        ctrl.reachScope = "global"
        ctrl.allowDefaultCopyLink = true
        ctrl.plainReachStatus = Self.globalLiveCopy
        ctrl.selectedScopeID = "entire_screen"
        ctrl.selectedEndRuleID = "never"
        ctrl.masterCapabilities = ["can_view_stream", "can_draw_own_layer"]
        ctrl.actorGrants = [
            ActorShareGrant(
                principal: "actor:maya",
                displayName: "Maya",
                provider: nil,
                capabilities: ["can_view_stream", "can_draw_own_layer"],
                endRuleID: "8h",
                joinURL: active ? "https://join.goxdive.com/r/room-4821-live#t=maya-cap&k=preview-e2ee-key" : nil
            ),
            ActorShareGrant(
                principal: "actor:design-team",
                displayName: "Design team",
                provider: nil,
                capabilities: ["can_view_stream", "can_draw_own_layer"],
                endRuleID: "never",
                joinURL: active ? "https://join.goxdive.com/r/room-4821-live#t=design-cap&k=preview-e2ee-key" : nil
            ),
            ActorShareGrant(
                principal: "actor:ada",
                displayName: "Ada",
                provider: "anthropic",
                capabilities: ["can_view_stream", "can_draw_own_layer"],
                endRuleID: "never",
                joinURL: active ? "https://join.goxdive.com/r/room-4821-live#t=ada-cap&k=preview-e2ee-key" : nil
            ),
        ]
        if active {
            ctrl.roomID = "room-4821-live"
            ctrl.alsoShared = [AlsoShared(surfaceID: "surf-notes", what: MoreToShare(scopeID: "window", target: "7", name: "Notes: Plan for the week", title: "Notes"))]
            ctrl.hostURL = "https://join.goxdive.com/r/room-4821-live#t=host-cap&k=preview-e2ee-key&m=host"
            ctrl.shareLink = "https://join.goxdive.com/r/room-4821-live#t=default-cap&k=preview-e2ee-key"
        }
        return ctrl
    }

    static func previewLoopbackRefusalSample() -> LiveSurfaceShareController {
        let ctrl = previewSample(active: true)
        ctrl.reachScope = "loopback"
        ctrl.allowDefaultCopyLink = false
        ctrl.plainReachStatus = Self.loopbackRefusalCopy
        ctrl.shareLink = nil
        return ctrl
    }
}

// MARK: - Plain-Language Help Tooltips (`?` popovers — zero bulky subtext walls)

enum LiveShareHelp {
    static let liveShare = SettingHelpContent(
        id: "sharing.live-share",
        title: "Live share",
        summary: "Creates a link to the screen or window you choose. Anyone with the link can watch until you stop or it ends."
    )
    static let whatYouShare = SettingHelpContent(
        id: "sharing.what-you-share",
        title: "What you share",
        summary: "Share your main screen, choose a screen, or show just one window. If you share a window, sharing stops when it closes."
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
    static let whoCanJoin = SettingHelpContent(
        id: "sharing.who-can-join",
        title: "Who can join",
        summary: "What people may do who come with your link. Whoever you add by name gets a link of their own, which you can end by itself."
    )
    static let joinShared = SettingHelpContent(
        id: "sharing.join-shared",
        title: "Join a shared screen",
        summary: "Paste a link somebody sent you. Their screen opens here, in xdive."
    )
    static let membership = SettingHelpContent(
        id: "sharing.membership",
        title: "What ethös sees",
        summary: "When ethös hosts a room, it sees who opened it, when, the names on invitations and the names of shared screens or apps. Only people in the room can see the picture."
    )
    static let ownServer = SettingHelpContent(
        id: "sharing.own-server",
        title: "Your own server",
        summary: "By default, ethös hosts rooms for members. To use your own server, enter its address here."
    )
}

// MARK: - Settings Pane View (Settings > "Share with friends")

struct LiveSurfaceShareView: View {
    @ObservedWhileSeen var state: AppState
    @ObservedWhileSeen var controller: LiveSurfaceShareController
    var onCompactTitleChange: ((Bool) -> Void)? = nil
    var staticSnapshot: Bool = false
    @ViewState private var showsQRCode = false
    @ViewState private var choosesWhatToKeepOut = false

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
            if !staticSnapshot { await state.refreshDeviceAttention() }
        }
        .onDisappear {
            controller.clearJoinError()
        }
    }

    @ViewBuilder
    private var sectionsContent: some View {
        shareSection
        ethosSection
        whoCanJoinSection
        joinSharedScreenSection
        spokenRepliesSection
        advancedSection
    }

    private var ethosSection: some View {
        SettingsSection(title: "ethös") {
            EthosMembershipRow(
                auth: controller.ethosAuth,
                hostActor: controller.ethosHostActorID,
                usesOwnServer: controller.usesOwnServer,
                staticSnapshot: staticSnapshot
            )
        }
    }

    // MARK: - Share

    private var shareSection: some View {
        SettingsSection(title: "Share") {
            if controller.isLive { liveRows } else { startRows }
            if controller.hostSound.closing && !(controller.isLive && controller.isStreamingMedia) {
                computerSoundRow(guest: false)
            }
            // Only for a whole screen. It can change while the share runs.
            if controller.keepsOutOfWholeScreen { keepOutRow }
        }
    }

    @ViewBuilder
    private var startRows: some View {
        SettingsRow(title: "Live share", help: AnyView(SettingHelpButton(LiveShareHelp.liveShare))) {
            ScreenLookTactileButton(title: controller.statusNote == AppState.noService ? "Try again" : "Start sharing", symbol: "rectangle.on.rectangle", variant: .primary, isBusy: controller.isBusy) {
                Task { await controller.startSharing() }
            }
        }
        if let note = controller.statusNote { noteText(note) } // why it stopped, or why it didn't start
        SettingsRow(title: "What you share", help: AnyView(SettingHelpButton(LiveShareHelp.whatYouShare))) {
            ScreenLookSegmentedControl(
                selection: $controller.selectedScopeID, options: controller.availableScopes.map { ($0.id, $0.shortLabel) },
                accessibilityLabel: "What you share"
            )
            .frame(width: 316)
        }
        if controller.activeScopeDefinition.needsTarget { targetPickerRow }
        SettingsRow(title: "When it ends", help: AnyView(SettingHelpButton(LiveShareHelp.whenItEnds))) {
            ScreenLookSegmentedControl(
                selection: $controller.selectedEndRuleID, options: controller.availableEndRules.map { ($0.id, $0.shortLabel) },
                accessibilityLabel: "When it ends"
            )
            .frame(width: 316)
        }
    }

    /// Everything that is shared now, each with its own end.
    @ViewBuilder
    private var liveRows: some View {
        let isRefused = controller.isLoopbackRefused
        SettingsRow(
            title: controller.ownerShareLabel, subtitle: controller.liveStatus, subtitleColour: isRefused ? P.cutaway : nil,
            leading: AnyView(Circle().fill(isRefused ? P.cutaway : controller.reachScope == "lan" ? P.hold : P.landed).frame(width: 8, height: 8).accessibilityLabel("Live"))
        ) {
            HStack(spacing: ScreenLookControlMetrics.gap) {
                if isRefused {
                    ScreenLookTactileButton(title: "Try again", symbol: "arrow.clockwise", isBusy: controller.isBusy) {
                        Task { await controller.retryConnection() }
                    }
                } else {
                    let isCopied = controller.copiedTargetID == "default"
                    ScreenLookTactileButton(
                        title: isCopied ? "Copied" : controller.copyLinkButtonTitle, symbol: isCopied ? "checkmark" : "link", variant: .secondary,
                        accessibilityLabelText: "Copy share link"
                    ) { controller.copyLink(controller.shareLink, targetID: "default") }
                    ScreenLookTactileButton(symbol: "qrcode", variant: .secondary, tooltip: "Show the QR code") { showsQRCode.toggle() }
                        .popover(isPresented: $showsQRCode, arrowEdge: .bottom) {
                            ScreenOpener.open("screen:xdive/share-qr-popover") { ShareQRCodePopoverContent(link: controller.shareLink ?? "") }
                        }
                }
                ScreenLookTactileButton(title: "Stop", variant: .destructive, accessibilityLabelText: "Stop sharing") {
                    Task { await controller.stopSharing() }
                }
            }
        }
        if controller.isStreamingMedia { computerSoundRow(guest: false) }
        if let note = controller.statusNote { noteText(note) }
        ForEach(controller.alsoShared) { shared in
            SettingsRow(title: shared.what.name) {
                ScreenLookTactileButton(symbol: "xmark", variant: .subtle, tooltip: "Stop sharing \(shared.what.name)") {
                    Task { await controller.stopAlsoSharing(shared) }
                }
            }
        }
        SettingsRow(title: "Also share") {
            ScreenLookDropdown<MoreToShare?>(
                selection: Binding(get: { nil }, set: { what in if let what { Task { await controller.alsoShare(what) } } }),
                options: controller.moreToShare.map {
                    ScreenLookDropdownOption(value: $0, label: $0.name, symbol: $0.scopeID == "display" ? "display" : "macwindow")
                },
                placeholder: "Pick a screen or window", minWidth: 160, maxWidth: 224, accessibilityLabel: "Also share"
            )
        }
        .task { await controller.refreshMoreToShare() }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didActivateApplicationNotification)) { _ in
            Task { await controller.refreshMoreToShare() }
        }
        if let note = controller.alsoShareNote { noteText(note) }
    }

    private func noteText(_ note: String, isProblem: Bool = false) -> some View {
        Text(note)
            .font(T.caption)
            .foregroundStyle(isProblem ? P.cutaway : P.ink2)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, SettingsMetrics.rowHorizontalPadding)
            .padding(.bottom, Theme.Space.s12)
    }

    private var targetPickerRow: some View {
        let scope = controller.activeScopeDefinition, isDisplay = scope.id == "display"
        // Tagged by window id: the share is of this window, never of another one from the same app.
        let options = isDisplay
            ? controller.availableDisplayNames.map { ScreenLookDropdownOption(value: $0, label: $0, symbol: "display") }
            : controller.windowChoices.map {
                ScreenLookDropdownOption(value: String($0.windowID), label: $0.title.isEmpty ? $0.appName : "\($0.appName): \($0.title)", symbol: "macwindow")
            }
        return SettingsRow(title: scope.label) {
            ScreenLookDropdown(
                selection: $controller.selectedScopeTarget, options: options, placeholder: isDisplay ? "Pick a screen" : "Pick a window",
                minWidth: 160, maxWidth: 224, accessibilityLabel: scope.label
            )
            // Reloads when the scope changes too, since the row itself stays in place when going from display to window.
            .task(id: controller.selectedScopeID) { await controller.refreshWindowChoices() }
        }
    }

    /// One row, however many apps are open. The menu has them all, each with its windows.
    private var keepOutRow: some View {
        let kept = controller.keptOutNames
        return SettingsRow(title: "Keep out of the picture", help: AnyView(SettingHelpButton(LiveShareHelp.keepOut))) {
            ScreenLookTactileButton(
                title: kept.isEmpty ? "Nothing" : kept.formatted(.list(type: .and)), variant: .secondary, isOpen: choosesWhatToKeepOut, opensMenu: true,
                truncates: true, accessibilityLabelText: "Keep out of the picture"
            ) { choosesWhatToKeepOut.toggle() }
                .frame(maxWidth: 224, alignment: .trailing)
                .popover(isPresented: $choosesWhatToKeepOut, arrowEdge: .bottom) {
                    ScreenOpener.open("screen:xdive/keep-out-menu") { KeepOutMenu(controller: controller) }
                }
        }
        .task { await controller.refreshKeepOutRows() }
    }

    // MARK: - Who can join

    private var whoCanJoinSection: some View {
        SettingsSection(title: "Who can join") {
            SettingsRow(
                title: "Anyone with the link", help: AnyView(SettingHelpButton(LiveShareHelp.whoCanJoin)), leading: face(symbol: "link")
            ) { whatTheyMayDo(LiveSurfaceShareController.everybody, name: "Anyone with the link") }

            ForEach(controller.actorGrants) { somebody in
                SettingsRow(title: somebody.displayName, subtitle: controller.howLong(somebody), leading: face(of: somebody)) {
                    HStack(spacing: ScreenLookControlMetrics.gap) {
                        whatTheyMayDo(somebody.principal, name: somebody.displayName)
                        if somebody.joinURL != nil, !controller.isLoopbackRefused {
                            let isCopied = controller.copiedTargetID == somebody.principal
                            ScreenLookTactileButton(
                                symbol: isCopied ? "checkmark" : "link", variant: .subtle, tooltip: isCopied ? "Copied" : "Copy \(somebody.displayName)'s link"
                            ) { controller.copyLink(somebody.joinURL, targetID: somebody.principal) }
                        }
                        ScreenLookTactileButton(symbol: "xmark", variant: .subtle, tooltip: "End \(somebody.displayName)'s access") {
                            Task { await controller.stopActorGrant(somebody.principal) }
                        }
                    }
                }
            }
            if let note = controller.accessNote { noteText(note, isProblem: true) }
            addSomebodyRow
        }
    }

    /// Each one includes the ones above it, so one choice says it all.
    /// Host-side friend control execution (`BiometricGate` + 30s stranger cooldown + ONE Door + `Esc×2` stop)
    /// is now live, so `"Can control (Asks you first)"` is offered honestly.
    private func whatTheyMayDo(_ principal: String, name: String) -> some View {
        let registry = controller.policyRegistry
        let current = controller.capabilities(of: principal) ?? []
        return ScreenLookDropdown(
            selection: Binding(
                get: { registry.most(of: current) },
                set: { most in Task { await controller.allow(most, for: principal) } }
            ),
            options: registry.capabilities.map {
                ScreenLookDropdownOption(value: $0.id, label: "Can \($0.shortLabel.lowercased())", subtitle: $0.requiresApproval ? "Asks you first" : nil)
            },
            minWidth: 112, maxWidth: 136, accessibilityLabel: "What \(name) may do"
        )
    }

    private func face(symbol: String) -> AnyView { AnyView(SettingsIcon(symbol: symbol, selected: false, size: 24)) }

    private func face(of somebody: ActorShareGrant) -> AnyView {
        guard let provider = somebody.provider else { return face(symbol: "person.fill") }
        return AnyView(ActorIdentityStack(actorId: somebody.displayName, size: 24, status: .idle, speechLevel: 0, provider: provider))
    }

    private var addSomebodyRow: some View {
        HStack(spacing: Theme.Space.s8) {
            ScreenLookTextField(placeholder: "Name", text: $controller.draftActorName, isStill: staticSnapshot, onSubmit: addSomebody)
            ScreenLookDropdown(
                selection: $controller.draftActorEndRuleID, simpleOptions: controller.availableEndRules.map { ($0.id, $0.shortLabel) },
                minWidth: 112, maxWidth: 136, accessibilityLabel: "When their link ends"
            )
            ScreenLookTactileButton(title: "Add", variant: .secondary, action: addSomebody)
                .disabled(controller.draftActorName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
        .padding(.horizontal, SettingsMetrics.rowHorizontalPadding)
        .padding(.vertical, SettingsMetrics.rowVerticalPadding)
    }

    private func addSomebody() {
        Task { await controller.addActorGrant(name: controller.draftActorName, endRuleID: controller.draftActorEndRuleID) }
    }

    // MARK: - Join a shared screen

    private var spokenRepliesSection: some View {
        SettingsSection(title: "Answers out loud") {
            SettingsRow(
                title: "Where you hear them"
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
                    accessibilityLabel: "Where you hear them"
                )
                .frame(width: 224)
            }
            if let problem = state.attentionProblem { noteText(problem, isProblem: true) }
            else if state.remotePlayerSelected { noteText("If this device disconnects, replies return to this Mac after 10 seconds or when you use it. Private replies wait for you.") }
            else if state.activeAttentionDevice != "mac" {
                noteText("Your \(state.activeAttentionDevice) isn’t ready for audio. Replies still play on this Mac. Private replies stay private.")
            }
        }
    }

    private func computerSoundRow(guest: Bool) -> some View {
        let sound = guest ? controller.guestSound : controller.hostSound
        let other = guest ? controller.hostSound : controller.guestSound
        let busy = other.active || other.closing
        return SettingsRow(title: "Computer sound", subtitle: busy && !sound.active ? "Stop sharing sound in the other room first." : sound.detail) {
            if sound == .permissionDenied {
                ScreenLookTactileButton(title: "Open Settings", variant: .secondary) {
                    PermissionsModel.open("Privacy_ScreenCapture")
                }
            }
            ScreenLookTactileButton(title: sound.actionTitle,
                                    variant: sound.active ? .destructive : .secondary,
                                    accessibilityLabelText: sound.closing ? "Stopping computer sound" : sound.active ? "Stop sharing computer sound" : "Share computer sound with this room") {
                controller.computerSoundPressed(sound, guest: guest)
            }.disabled(sound.closing || (busy && !sound.active))
        }
    }

    private var joinSharedScreenSection: some View {
        SettingsSection(title: "Join a shared screen") {
            if controller.isInFriendsRoom {
                SettingsRow(title: "In a friend's room") {
                    HStack(spacing: ScreenLookControlMetrics.gap) {
                        let isShared = controller.sharedInRoom != nil
                        ScreenLookTactileButton(
                            title: isShared ? "Stop sharing" : "Share", variant: .secondary, isBusy: controller.startingInRoom != nil,
                            accessibilityLabelText: isShared ? "Stop sharing your screen in the room" : "Share your screen in the room"
                        ) { Task { await controller.toggleSharingInRoom() } }
                        ScreenLookTactileButton(
                            title: controller.isTalking ? "Mute" : "Talk", variant: .secondary,
                            accessibilityLabelText: controller.isTalking ? "Turn your microphone off" : "Talk to the room"
                        ) { Task { await controller.toggleTalking() } }
                        ScreenLookTactileButton(title: "Leave", variant: .destructive, accessibilityLabelText: "Leave the room") { controller.leaveRoom() }
                    }
                }
                computerSoundRow(guest: true)
            } else {
                HStack(spacing: Theme.Space.s8) {
                    ScreenLookTextField(placeholder: "Paste a share link", text: $controller.joinLinkDraft, isStill: staticSnapshot) { controller.joinSharedScreen() }
                    SettingHelpButton(LiveShareHelp.joinShared)
                    ScreenLookTactileButton(title: "Join", variant: .secondary, accessibilityLabelText: "Join shared screen") { controller.joinSharedScreen() }
                        .disabled(controller.joinLinkDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
                .padding(.horizontal, SettingsMetrics.rowHorizontalPadding)
                .padding(.vertical, SettingsMetrics.rowVerticalPadding)
            }
            if !controller.isInFriendsRoom && controller.guestSound.closing { computerSoundRow(guest: true) }
            if let note = controller.joinNote { noteText(note) }
            if let problem = controller.joinError { noteText(problem, isProblem: true) }
        }
    }

    // MARK: - Advanced

    private var advancedSection: some View {
        SettingsSection(title: "Advanced") {
            SettingsRow(title: "Your own server", help: AnyView(SettingHelpButton(LiveShareHelp.ownServer))) {
                ScreenLookTextField(placeholder: "https://share.example.com", text: $controller.ownServer, monospaced: true, isStill: staticSnapshot) {
                    Task { await controller.askOwnServer() }
                }
                .frame(width: 224)
                .accessibilityLabel("Your own server")
            }
            if let note = controller.serverNote { noteText(note.words, isProblem: note.isProblem) }
        }
    }
}

/// The open apps to leave out of the picture, each with its windows when it has more than one.
struct KeepOutMenu: View {
    @ObservedObject var controller: LiveSurfaceShareController

    var body: some View {
        MenuCard {
            MenuCardLines(high: 320) {
                ForEach(controller.keepOutRows) { app in
                    let isOut = controller.isKeptOut(app)
                    if app.bundleID != nil {
                        ScreenLookMenuRow(label: app.name, symbol: "app", trailingSymbol: isOut ? "checkmark" : nil) { controller.setKeptOutApp(app, !isOut) }
                            .accessibilityAddTraits(isOut ? .isSelected : [])
                    }
                    if !isOut, app.bundleID == nil || app.windows.count > 1 {
                        ForEach(app.windows) { window in
                            let isWindowOut = controller.keptOutWindowIDs.contains(window.windowID)
                            ScreenLookMenuRow(
                                label: window.title.isEmpty ? app.name : window.title, symbol: "macwindow", trailingSymbol: isWindowOut ? "checkmark" : nil
                            ) { controller.setKeptOutWindow(window.windowID, !isWindowOut) }
                                .accessibilityAddTraits(isWindowOut ? .isSelected : [])
                                .padding(.leading, app.bundleID == nil ? 0 : Theme.Space.s16)
                        }
                    }
                }
            }
        }
        .background(P.surface)
        // Apps that open or close meanwhile: the list is read again.
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didLaunchApplicationNotification)) { _ in
            Task { await controller.refreshKeepOutRows() }
        }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didTerminateApplicationNotification)) { _ in
            Task { await controller.refreshKeepOutRows() }
        }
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

extension RoomVideoSender.ComputerSound {
    var actionTitle: String {
        if closing { return "Stopping…" }
        return active ? "Stop sound" : self == .permissionDenied ? "Try again" : "Share sound"
    }

    var detail: String {
        switch self {
        case .off: "Computer sound is off. Sharing includes app sounds and notifications."
        case .starting: "Waiting for macOS…"
        case .stopping: "Sound is no longer being sent. Stopping recording…"
        case .stopDelayed: "Sound is no longer being sent. macOS is still recording. You can stop it in the menu bar."
        case .waiting: "Waiting for a room connection that can receive sound."
        case .sharing: "Sending app sounds and notifications to the room."
        case .denied: "Check your room connection and permission to share, then try again."
        case .permissionDenied: "Allow xdive in Screen & System Audio Recording, then try again."
        case .failed: "Computer sound stopped. Try sharing again."
        }
    }
}
