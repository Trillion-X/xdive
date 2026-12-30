import AppKit
import ApplicationServices
import Combine
import CoreGraphics
import Foundation
import XdiveCore

// MARK: - One picture on the wall

/// A screen from another computer. Whoever receives it draws it, and does whatever the person does on it.
public struct SharedScreen: Identifiable {
    public let id: String
    /// Whose it is.
    public let name: String
    /// What their computer is called, when they said so.
    public let computer: String?
    public let size: CGSize
    /// `"requestable"`, `"requested"`, or `"granted"` (Wave 2 host-approved friend control).
    public let controlState: String
    /// Guest asks the host for control of this shared screen.
    public let onRequestControl: (@MainActor () -> Void)?
    /// Guest cancels a pending control request (Brand lock: clicking `Requested…` cancels cleanly).
    public let onCancelControlRequest: (@MainActor () -> Void)?
    /// Guest voluntarily hands back active control to the host.
    public let onHandBackControl: (@MainActor () -> Void)?
    /// Sends a validated normalized input event to the host over the checked E2EE control lane.
    public let sendControlInput: (@Sendable (SurfaceInputEvent) async throws -> Void)?
    /// A new view of it each time. It costs nothing once it's in no window.
    public let view: @MainActor () -> NSView

    public init(
        id: String,
        name: String,
        computer: String? = nil,
        size: CGSize = CGSize(width: 1600, height: 1000),
        controlState: String = "requestable",
        onRequestControl: (@MainActor () -> Void)? = nil,
        onCancelControlRequest: (@MainActor () -> Void)? = nil,
        onHandBackControl: (@MainActor () -> Void)? = nil,
        sendControlInput: (@Sendable (SurfaceInputEvent) async throws -> Void)? = nil,
        view: @escaping @MainActor () -> NSView
    ) {
        self.id = id
        self.name = name
        self.computer = computer
        self.size = size
        self.controlState = controlState
        self.onRequestControl = onRequestControl
        self.onCancelControlRequest = onCancelControlRequest
        self.onHandBackControl = onHandBackControl
        self.sendControlInput = sendControlInput
        self.view = view
    }
}

/// Somebody in the room with the person, on a connection that was checked. They may share a screen or not.
public struct RoomFriend: Identifiable, Equatable, Sendable {
    public let id: String
    public let name: String
    /// They see what this Mac shares.
    public let watches: Bool
    public init(id: String, name: String, watches: Bool) { (self.id, self.name, self.watches) = (id, name, watches) }
}

/// Host surface geometry used for pixel-locked normalized `(u, v)` -> target coordinate mapping.
/// Mirrors `tools/share-live-screens-and-surfaces/do-work/surface_coords.py#SurfaceBounds`.
public struct SurfaceCoordBounds: Codable, Equatable, Sendable {
    public let originX: CGFloat
    public let originY: CGFloat
    public let widthPt: CGFloat
    public let heightPt: CGFloat
    public let backingScale: CGFloat
    public let streamW: CGFloat
    public let streamH: CGFloat

    public init(
        originX: CGFloat = 0,
        originY: CGFloat = 0,
        widthPt: CGFloat,
        heightPt: CGFloat,
        backingScale: CGFloat = 1.0,
        streamW: CGFloat? = nil,
        streamH: CGFloat? = nil
    ) {
        self.originX = originX.isFinite ? originX : 0
        self.originY = originY.isFinite ? originY : 0
        self.widthPt = max(1, widthPt.isFinite ? widthPt : 1280)
        self.heightPt = max(1, heightPt.isFinite ? heightPt : 800)
        self.backingScale = max(0.5, backingScale.isFinite ? backingScale : 1.0)
        self.streamW = max(1, (streamW ?? (self.widthPt * self.backingScale)))
        self.streamH = max(1, (streamH ?? (self.heightPt * self.backingScale)))
    }
}

/// One picture on the wall: an AI's desktop, an AI's window, one of the person's own computers, or a friend's screen.
public struct SurfaceTile: Identifiable, Equatable, @unchecked Sendable {
    public let id: String
    public let actor: ActorSeen
    public let providerID: String
    public let locality: String
    public let title: String
    public let computerID: String
    public let surfaceID: String
    public let displayID: CGDirectDisplayID?
    public let windowID: CGWindowID?
    public let feedState: ActorSurfaceFeedState
    public let frameImage: CGImage?
    /// The same picture as it is now, for whoever shows it.
    public var live: LivePicture?
    public let bounds: SurfaceCoordBounds
    /// Whether the person can step into it here.
    public let supportsInputRouting: Bool
    public let frameSeq: Int
    /// The desktop this is a picture of. Nil for a window, and for a friend's screen.
    public let desktop: AIDesktop?
    /// The friend's screen this is, when it is one.
    public let shared: SharedScreen?
    /// The person's own computer whose screen this shows. It is only looked at.
    public let computer: ComputerNow?
    /// It stands for the computer itself, and not for an AI that works on it.
    public var isComputer: Bool { providerID == "own_computer" }
    /// There is a live screen to see. An unattached or blank/closed window with no rendered picture stays in "Without a screen".
    public var hasScreen: Bool {
        if desktop != nil || shared != nil || computer?.entry.hasScreen == true { return true }
        if frameImage != nil { return true }
        if windowID != nil {
            if case .noAttachedSurface = feedState.status { return false }
            return true
        }
        return false
    }

    public init(
        id: String,
        actor: ActorSeen,
        providerID: String,
        locality: String,
        title: String,
        computerID: String = AIDesktop.thisComputer,
        surfaceID: String? = nil,
        displayID: CGDirectDisplayID? = nil,
        windowID: CGWindowID? = nil,
        feedState: ActorSurfaceFeedState,
        frameImage: CGImage? = nil,
        bounds: SurfaceCoordBounds = SurfaceCoordBounds(widthPt: 1280, heightPt: 800),
        supportsInputRouting: Bool = true,
        frameSeq: Int = 0,
        desktop: AIDesktop? = nil,
        shared: SharedScreen? = nil,
        computer: ComputerNow? = nil
    ) {
        self.id = id
        self.actor = actor
        self.providerID = providerID
        self.locality = locality
        self.title = title
        self.computerID = computerID
        self.surfaceID = surfaceID ?? id
        self.displayID = displayID
        self.windowID = windowID
        self.feedState = feedState
        self.frameImage = frameImage
        self.bounds = bounds
        self.supportsInputRouting = supportsInputRouting
        self.frameSeq = frameSeq
        self.desktop = desktop
        self.shared = shared
        self.computer = computer
    }

    @MainActor public var picture: CGImage? { live?.image ?? frameImage }
    /// What it shows is from before: nobody takes a picture of it any more.
    public var isOld: Bool { if case .noAttachedSurface = feedState.status { frameImage != nil } else { false } }

    public static func == (lhs: SurfaceTile, rhs: SurfaceTile) -> Bool {
        lhs.id == rhs.id
            && lhs.actor == rhs.actor
            && lhs.providerID == rhs.providerID
            && lhs.locality == rhs.locality
            && lhs.title == rhs.title
            && lhs.computerID == rhs.computerID
            && lhs.surfaceID == rhs.surfaceID
            && lhs.displayID == rhs.displayID
            && lhs.windowID == rhs.windowID
            && lhs.feedState == rhs.feedState
            && lhs.bounds == rhs.bounds
            && lhs.supportsInputRouting == rhs.supportsInputRouting
            && lhs.frameSeq == rhs.frameSeq
            && lhs.desktop == rhs.desktop
            && lhs.shared?.id == rhs.shared?.id
            && lhs.shared?.controlState == rhs.shared?.controlState
            && lhs.computer == rhs.computer
            && lhs.frameImage === rhs.frameImage
            && lhs.live === rhs.live
    }

    /// Somebody who is here and shows nothing. There is nothing to open.
    public static func fromFriend(_ friend: RoomFriend) -> SurfaceTile {
        let id = "friend:\(friend.id)"
        return SurfaceTile(
            id: "tile:\(id)",
            actor: ActorSeen(id: id, name: friend.name, voice: nil, working_on: friend.watches ? "Sees your screen" : nil, speaking: false),
            providerID: "webrtc_peer",
            locality: "remote",
            title: friend.name,
            computerID: id,
            feedState: ActorSurfaceFeedState(actorID: id, providerID: "webrtc_peer", tierID: "dormant", status: .dormant),
            supportsInputRouting: false
        )
    }

    public var isFriendWithoutScreen: Bool { providerID == "webrtc_peer" && shared == nil }

    /// An AI has another connection now and then, and is still the same one at the same place.
    public static func id(of actor: ActorSeen) -> String { "tile:local:" + (actor.canonicalKey.flatMap { $0.isEmpty ? nil : $0 } ?? actor.id) }

    /// Build a unified `SurfaceTile` for any local actor from Phase S2 `ActorSurfaceStreamHub` state.
    public static func fromLocal(
        actor: ActorSeen,
        feedState: ActorSurfaceFeedState?,
        frame: ActorSurfaceFrame?,
        attachment: ActorSurfaceAttachment?,
        bounds: SurfaceCoordBounds? = nil,
        on computer: ComputerNow? = nil
    ) -> SurfaceTile {
        let resolvedProvider = attachment?.providerID ?? frame?.providerID ?? feedState?.providerID ?? "activity_canvas"
        let resolvedState = feedState ?? ActorSurfaceFeedState(
            actorID: actor.id,
            providerID: resolvedProvider,
            tierID: "live",
            status: attachment != nil ? .waitingForFirstFrame : .noAttachedSurface(reason: "No desktop yet"),
            isIsolatedDesktop: resolvedProvider == "virtual_display"
        )
        let there = computer?.last?.picture
        let resolvedBounds = bounds ?? SurfaceCoordBounds(widthPt: CGFloat(max(1, frame?.width ?? there?.width ?? 1280)), heightPt: CGFloat(max(1, frame?.height ?? there?.height ?? 800)))
        let label = attachment?.label ?? frame?.windowTitle ?? frame?.appName ?? ActiveActors.shortName(for: actor.name)
        return SurfaceTile(
            id: id(of: actor),
            actor: actor,
            providerID: resolvedProvider,
            locality: "local",
            title: label,
            computerID: AIDesktop.thisComputer,
            surfaceID: "local:\(actor.id)",
            displayID: frame?.displayID,
            windowID: attachment?.windowID ?? (frame?.windowID == 0 ? nil : frame?.windowID),
            feedState: resolvedState,
            frameImage: frame?.image,
            bounds: resolvedBounds,
            supportsInputRouting: resolvedProvider == "virtual_display"
                || resolvedProvider == "desktop_independent_window"
                || (computer?.entry.supportsRemoteControl == true),
            frameSeq: resolvedState.frameCount,
            computer: computer
        )
    }

    /// The picture of one desktop, under its own name. `owner` is the AI it belongs to; until it has one, it stands for itself.
    public static func fromDesktop(_ desktop: AIDesktop, owner: ActorSeen?, feedState: ActorSurfaceFeedState?, frame: ActorSurfaceFrame?) -> SurfaceTile {
        let size = frame.map { CGSize(width: $0.width, height: $0.height) } ?? CGSize(width: 1280, height: 800)
        return SurfaceTile(
            id: "tile:\(desktop.id)",
            actor: owner ?? ActorSeen(id: desktop.id, name: desktop.name, voice: nil, working_on: nil, speaking: false),
            providerID: "virtual_display",
            locality: "local",
            title: desktop.name,
            computerID: desktop.computerID,
            surfaceID: desktop.id,
            displayID: desktop.displayID,
            feedState: feedState ?? ActorSurfaceFeedState(actorID: desktop.id, providerID: "virtual_display", tierID: "live", status: .waitingForFirstFrame, isIsolatedDesktop: true),
            frameImage: frame?.image,
            bounds: SurfaceCoordBounds(widthPt: size.width, heightPt: size.height),
            supportsInputRouting: desktop.displayID != nil,
            frameSeq: feedState?.frameCount ?? 0,
            desktop: desktop
        )
    }

    /// One of the person's own computers, in a column of its own. This Mac stands with its desktops.
    public static func fromComputer(_ computer: ComputerNow) -> SurfaceTile {
        let name = computer.entry.name, picture = computer.last?.picture
        return SurfaceTile(
            id: "tile:computer:\(name)",
            actor: ActorSeen(id: "computer:\(name)", name: name, voice: nil, working_on: nil, speaking: false),
            providerID: "own_computer",
            locality: computer.entry.ssh == nil ? "local" : "remote",
            title: name,
            computerID: computer.entry.ssh == nil ? AIDesktop.thisComputer : name,
            feedState: ActorSurfaceFeedState(actorID: "computer:\(name)", providerID: "own_computer", tierID: "live", status: .waitingForFirstFrame, isIsolatedDesktop: true),
            bounds: SurfaceCoordBounds(widthPt: CGFloat(picture?.width ?? 1280), heightPt: CGFloat(picture?.height ?? 800)),
            supportsInputRouting: computer.entry.supportsRemoteControl,
            computer: computer
        )
    }

    /// A friend's screen, in the column of their computer.
    public static func fromShared(_ screen: SharedScreen) -> SurfaceTile {
        SurfaceTile(
            id: "tile:shared:\(screen.id)",
            actor: ActorSeen(id: "shared:\(screen.id)", name: screen.name, voice: nil, working_on: nil, speaking: false),
            providerID: "webrtc_peer",
            locality: "remote",
            title: screen.name,
            computerID: screen.computer ?? "\(ActiveActors.shortName(for: screen.name))'s computer",
            surfaceID: screen.id,
            feedState: ActorSurfaceFeedState(actorID: "shared:\(screen.id)", providerID: "webrtc_peer", tierID: "live", status: .waitingForFirstFrame, isIsolatedDesktop: true),
            bounds: SurfaceCoordBounds(widthPt: screen.size.width, heightPt: screen.size.height),
            supportsInputRouting: screen.controlState == "granted",
            shared: screen
        )
    }
}

// MARK: - DATA-Driven Surface Capability Contract (`surface.capabilities.v1`)

/// Open DATA row describing one human-visible action on any surface (`surface.capabilities.v1`).
/// Uses open string IDs (never a closed UI enum) and plain human words (`EXPERIENCE.md`).
public struct SurfaceCapabilityAction: Codable, Equatable, Hashable, Identifiable, Sendable {
    public let id: String
    public let label: String
    public let activeLabel: String?
    public let symbol: String
    public let activeSymbol: String?
    /// `"primary"` (3–4 calm footer controls) or `"overflow"` (contextual `...` menu).
    public let tier: String
    public let requiresApproval: Bool
    public let tooltip: String?

    public init(
        id: String,
        label: String,
        activeLabel: String? = nil,
        symbol: String,
        activeSymbol: String? = nil,
        tier: String = "primary",
        requiresApproval: Bool = false,
        tooltip: String? = nil
    ) {
        self.id = id
        self.label = label
        self.activeLabel = activeLabel
        self.symbol = symbol
        self.activeSymbol = activeSymbol
        self.tier = tier
        self.requiresApproval = requiresApproval
        self.tooltip = tooltip
    }
}

/// Open DATA row describing one contextual command inside `SurfaceCommandPalette` (`⌘K` / `...`, Wave 3).
/// Uses open string IDs and Brand-locked plain English (`EXPERIENCE.md`, zero raw endpoints).
public struct SurfacePaletteCommand: Codable, Equatable, Hashable, Identifiable, Sendable {
    public let id: String
    /// Calm sentence-case group title (`"Share and capture"`, `"Screen and devices"`, `"Memory and voice"`).
    public let group: String
    public let title: String
    public let subtitle: String
    public let symbol: String
    /// Optional quiet right-aligned keyboard cue (e.g. `"⌃⌥"`), never in parentheses in `title`.
    public let shortcut: String?
    /// True when selecting the command drills down in-place inside the same `440pt` palette.
    public let opensSubView: Bool

    public init(
        id: String,
        group: String,
        title: String,
        subtitle: String,
        symbol: String,
        shortcut: String? = nil,
        opensSubView: Bool = false
    ) {
        self.id = id
        self.group = group
        self.title = title
        self.subtitle = subtitle
        self.symbol = symbol
        self.shortcut = shortcut
        self.opensSubView = opensSubView
    }
}

/// Pure two-step Escape navigation state machine for `SurfaceCommandPalette` (Brand lock #4).
public struct SurfacePaletteNavigationState: Equatable, Sendable {
    public enum EscapeOutcome: Equatable, Sendable {
        case steppedBack
        case closed
    }

    public var isOpen: Bool
    public var activeSubViewID: String?
    public var query: String
    public var selectedIndex: Int

    public init(
        isOpen: Bool = false,
        activeSubViewID: String? = nil,
        query: String = "",
        selectedIndex: Int = 0
    ) {
        self.isOpen = isOpen
        self.activeSubViewID = activeSubViewID
        self.query = query
        self.selectedIndex = selectedIndex
    }

    public mutating func open(subViewID: String? = nil) {
        isOpen = true
        activeSubViewID = subViewID
        query = ""
        selectedIndex = 0
    }

    public mutating func drillInto(_ subViewID: String) {
        activeSubViewID = subViewID
    }

    /// First Esc inside any drill-down steps back to the palette list; second Esc closes cleanly.
    @discardableResult
    public mutating func handleEscape() -> EscapeOutcome {
        if activeSubViewID != nil {
            activeSubViewID = nil
            return .steppedBack
        }
        isOpen = false
        query = ""
        selectedIndex = 0
        return .closed
    }
}

/// ONE canonical capability & permission contract resolved for any surface (`surface.capabilities.v1`).
/// Drives `SurfaceActionDock` uniformly across own computers (`Mac 2`, `Crokon on Mac 2`),
/// local AI desktops, friend shared screens, and future targets without hardcoded `if tile.shared == nil` branches.
public struct SurfaceCapabilityContract: Equatable, Sendable {
    public static let currentSchemaVersion = "surface.capabilities.v1"

    public let schemaVersion: String
    /// `"owner"` or `"guest"`.
    public let ownership: String
    /// `"granted"`, `"requestable"`, or `"unavailable"`.
    public let controlState: String
    /// `"own_computer_ssh"`, `"local_virtual_display"`, `"local_window"`, `"room_peer"`, or `"none"`.
    public let transportKind: String
    public let targetDisplayName: String
    public let actions: [SurfaceCapabilityAction]
    /// Contextual secondary commands exposed through ONE `SurfaceCommandPalette` (`⌘K` / `...`, Wave 3).
    public let paletteCommands: [SurfacePaletteCommand]

    public var primaryActions: [SurfaceCapabilityAction] { actions.filter { $0.tier == "primary" } }
    public var overflowActions: [SurfaceCapabilityAction] { actions.filter { $0.tier == "overflow" } }
    public var supportsDirectControl: Bool { controlState == "granted" }
    public func has(_ id: String) -> Bool { actions.contains { $0.id == id } }
    public func hasPaletteCommand(_ id: String) -> Bool { paletteCommands.contains { $0.id == id } }

    /// Brand-locked sentence-case group order; empty groups are omitted cleanly.
    public static let paletteGroupOrder = [
        "Share and capture",
        "Screen and devices",
        "Memory and voice",
    ]

    /// Commands that act on the Wall without selecting or opening a tile.
    public static func resolveForWall(isRoomShareActive: Bool = false) -> SurfaceCapabilityContract {
        var palette = [clipCommand]
        if isRoomShareActive {
            palette.append(SurfacePaletteCommand(
                id: "hide_from_room",
                group: "Share and capture",
                title: "Hide from room",
                subtitle: "Stop sharing your screen with the room",
                symbol: "eye.slash"
            ))
        }
        palette += commonPalette(canCircleAndSpeak: true)
        return SurfaceCapabilityContract(
            schemaVersion: currentSchemaVersion,
            ownership: "owner",
            controlState: "unavailable",
            transportKind: "none",
            targetDisplayName: "the Wall",
            actions: [],
            paletteCommands: palette
        )
    }

    private static let clipCommand = SurfacePaletteCommand(
        id: "clip_last_30s",
        group: "Share and capture",
        title: "Clip last 30 seconds",
        subtitle: "",
        symbol: "film"
    )

    private static func commonPalette(
        canCircleAndSpeak: Bool,
        surfaceCommands: [SurfacePaletteCommand] = []
    ) -> [SurfacePaletteCommand] {
        var palette: [SurfacePaletteCommand] = []
        // Group 2: Screen and devices
        palette.append(SurfacePaletteCommand(
            id: "cursor_look",
            group: "Screen and devices",
            title: "Cursor look",
            subtitle: "Cursor size and highlight",
            symbol: "cursorarrow.motionlines",
            opensSubView: true
        ))
        if canCircleAndSpeak {
            palette.append(SurfacePaletteCommand(
                id: "circle_and_speak",
                group: "Screen and devices",
                title: "Circle and speak",
                subtitle: "Hold to circle anything on screen while talking",
                symbol: "lasso.badge.sparkles",
                shortcut: "⌃⌥"
            ))
        }
        palette.append(SurfacePaletteCommand(
            id: "handoff_device",
            group: "Screen and devices",
            title: "Hand off to iPhone or Watch",
            subtitle: "Send voice to iPhone or Apple Watch",
            symbol: "iphone.and.arrow.forward",
            opensSubView: true
        ))

        palette += surfaceCommands

        // Group 3: Memory and voice
        palette.append(SurfacePaletteCommand(
            id: "search_memory",
            group: "Memory and voice",
            title: "Search screen memory",
            subtitle: "Find facts remembered from your screens",
            symbol: "magnifyingglass",
            opensSubView: true
        ))
        palette.append(SurfacePaletteCommand(
            id: "spoken_words",
            group: "Memory and voice",
            title: "Spoken words",
            subtitle: "Help voice catch names like “ethös”",
            symbol: "waveform",
            opensSubView: true
        ))
        palette.append(SurfacePaletteCommand(
            id: "ai_teams",
            group: "Memory and voice",
            title: "AI teams",
            subtitle: "Join a saved team or switch AI presets",
            symbol: "person.2",
            opensSubView: true
        ))

        return palette
    }

    public static func resolve(
        for tile: SurfaceTile,
        targetName: String,
        hasPeople: Bool,
        canGiveDesktop: Bool = false,
        hasPinnedDrawings: Bool = false,
        isRoomShareActive: Bool = false,
        composerOpen: Bool = false
    ) -> SurfaceCapabilityContract {
        let isRemoteOwnComputer = tile.computer.map { !$0.entry.isThisMac } == true
        let isFriendShared = tile.shared != nil

        let ownership = isFriendShared ? "guest" : "owner"
        let transportKind: String = {
            if tile.computer?.entry.supportsRemoteControl == true { return "own_computer_ssh" }
            if tile.desktop != nil && tile.supportsInputRouting { return "local_virtual_display" }
            if tile.windowID != nil && tile.supportsInputRouting { return "local_window" }
            if isFriendShared { return "room_peer" }
            return "none"
        }()
        let controlState: String = {
            if let shared = tile.shared {
                if shared.controlState == "granted" || tile.supportsInputRouting { return "granted" }
                if shared.controlState == "requested" || shared.controlState == "sending" { return shared.controlState }
                return "requestable"
            }
            if tile.supportsInputRouting { return "granted" }
            return "unavailable"
        }()

        var actions: [SurfaceCapabilityAction] = []

        if isFriendShared {
            // Friend's shared screen: Request control / Requested… (click to cancel) / Control · Draw · Knock inline.
            switch controlState {
            case "granted":
                actions.append(SurfaceCapabilityAction(
                    id: "control",
                    label: "Control",
                    activeLabel: "Hand back",
                    symbol: "cursorarrow",
                    activeSymbol: "arrow.uturn.backward",
                    tier: "primary",
                    tooltip: "Click and type on \(targetName)'s screen"
                ))
            case "sending", "requested":
                let sending = controlState == "sending"
                actions.append(SurfaceCapabilityAction(
                    id: "cancel_control_request",
                    label: sending ? "Sending…" : "Requested…",
                    symbol: "cursorarrow",
                    tier: "primary",
                    requiresApproval: true,
                    tooltip: sending ? "Sending request to \(targetName) · Click to cancel" : "Waiting for \(targetName) · Click to cancel"
                ))
            default:
                actions.append(SurfaceCapabilityAction(
                    id: "request_control",
                    label: "Request control",
                    symbol: "cursorarrow",
                    tier: "primary",
                    requiresApproval: true,
                    tooltip: "Ask \(targetName) to let you click and type"
                ))
            }
            actions.append(SurfaceCapabilityAction(
                id: "draw",
                label: "Draw",
                symbol: "pencil.tip",
                tier: "primary",
                tooltip: "Draw on \(targetName)'s screen"
            ))
            actions.append(SurfaceCapabilityAction(
                id: "knock",
                label: "Knock",
                activeLabel: "Knocked",
                symbol: "hand.raised",
                activeSymbol: "checkmark",
                tier: "primary",
                tooltip: "Knock to get \(targetName)'s attention"
            ))
        } else {
            // Own computer (`Mac 2`, `Crokon on Mac 2`), local desktop, or actor tile:
            // Keep 3 calm primary footer controls: Control (when granted) · Draw (when screen) · Talk (when person/AI).
            if controlState == "granted" {
                actions.append(SurfaceCapabilityAction(
                    id: "control",
                    label: "Control",
                    activeLabel: "Hand back",
                    symbol: "cursorarrow",
                    activeSymbol: "arrow.uturn.backward",
                    tier: "primary",
                    tooltip: "Click and type on \(targetName)"
                ))
            }
            if tile.hasScreen {
                actions.append(SurfaceCapabilityAction(
                    id: "draw",
                    label: "Draw",
                    symbol: "pencil.tip",
                    tier: "primary",
                    tooltip: "Draw on \(targetName)"
                ))
            }
            if hasPeople || !tile.isComputer {
                actions.append(SurfaceCapabilityAction(
                    id: "talk",
                    label: composerOpen ? "Close chat" : "Talk",
                    symbol: composerOpen ? "chevron.down" : "bubble.left",
                    tier: "primary",
                    tooltip: composerOpen ? "Close chat" : "Write to \(targetName)"
                ))
            }
            if !tile.hasScreen && canGiveDesktop && !tile.isComputer {
                actions.append(SurfaceCapabilityAction(
                    id: "give_desktop",
                    label: "Give \(targetName) a desktop",
                    symbol: "plus",
                    tier: "primary"
                ))
            }
            if isRemoteOwnComputer {
                // Keep own-computer footer calm (<= 3 primary buttons); Knock lives cleanly inside `...`.
                actions.append(SurfaceCapabilityAction(
                    id: "knock",
                    label: "Knock on \(tile.computer?.entry.name ?? targetName)",
                    activeLabel: "Knocked",
                    symbol: "hand.raised",
                    activeSymbol: "checkmark",
                    tier: "overflow",
                    tooltip: "Knock on \(tile.computer?.entry.name ?? targetName)"
                ))
            }
        }

        if hasPinnedDrawings {
            actions.append(SurfaceCapabilityAction(
                id: "clear_drawings",
                label: "Clear drawings",
                symbol: "trash",
                tier: "overflow"
            ))
        }

        // Wave 3 honest palette commands (`surface.capabilities.v1`): include ONLY capabilities live for this surface.
        var palette: [SurfacePaletteCommand] = []

        // Group 1: Share and capture
        palette.append(SurfacePaletteCommand(
            id: "drop_file",
            group: "Share and capture",
            title: "Drop a file…",
            subtitle: "",
            symbol: "paperclip"
        ))
        if !isFriendShared && tile.hasScreen {
            palette.append(clipCommand)
        }
        if tile.hasScreen {
            palette.append(SurfacePaletteCommand(
                id: "handwriting_to_text",
                group: "Share and capture",
                title: "Turn handwriting into text",
                subtitle: "Convert drawn notes on this screen to clean text",
                symbol: "text.viewfinder"
            ))
            palette.append(SurfacePaletteCommand(
                id: "export_overlay",
                group: "Share and capture",
                title: "Export drawings",
                subtitle: "",
                symbol: "square.and.arrow.up"
            ))
            palette.append(SurfacePaletteCommand(
                id: "layer_to_slide",
                group: "Share and capture",
                title: "Save as slide",
                subtitle: "",
                symbol: "rectangle.on.rectangle"
            ))
        }
        if isRoomShareActive || isFriendShared {
            palette.append(SurfacePaletteCommand(
                id: "hide_from_room",
                group: "Share and capture",
                title: "Hide from room",
                subtitle: "Keep your overlay private during live sharing",
                symbol: "eye.slash"
            ))
        }

        var surfaceCommands: [SurfacePaletteCommand] = []
        if tile.hasScreen {
            surfaceCommands.append(SurfacePaletteCommand(
                id: "ask_screen",
                group: "Screen and devices",
                title: "Ask about this screen",
                subtitle: "Ask a question about what’s visible",
                symbol: "questionmark.bubble",
                opensSubView: true
            ))
        }
        if !tile.isComputer && !isFriendShared && !tile.isFriendWithoutScreen {
            surfaceCommands.append(SurfacePaletteCommand(
                id: "rename_actor",
                group: "Screen and devices",
                title: "Rename actor",
                subtitle: "Change the name you use to reach this actor",
                symbol: "pencil",
                opensSubView: true
            ))
        }
        palette += commonPalette(canCircleAndSpeak: tile.hasScreen, surfaceCommands: surfaceCommands)

        return SurfaceCapabilityContract(
            schemaVersion: currentSchemaVersion,
            ownership: ownership,
            controlState: controlState,
            transportKind: transportKind,
            targetDisplayName: targetName,
            actions: actions,
            paletteCommands: palette
        )
    }
}

/// Transport adapter for forwarding validated normalized `SurfaceInputEvent`s to an own remote computer.
public protocol RemoteSurfaceInputTransport: Sendable {
    func send(_ event: SurfaceInputEvent, to computerID: String) async throws
}

// MARK: - Interactive Input Routing (Normalized `(u, v)` -> Target Coords, Zero Focus Stealing)

/// Contained video rectangle inside an aspect-fit viewer container.
/// 100% numeric parity with `tools/share-live-screens-and-surfaces/do-work/surface_coords.py#ContainedRect`.
public struct SurfaceContainedRect: Equatable, Sendable {
    public let offsetX: CGFloat
    public let offsetY: CGFloat
    public let renderW: CGFloat
    public let renderH: CGFloat
    public let scale: CGFloat
}

/// Mapped host coordinate result matching `surface_coords.py#normalized_to_host`.
public struct SurfaceMappedPoint: Equatable, Sendable {
    public let u: CGFloat
    public let v: CGFloat
    public let screenX: CGFloat
    public let screenY: CGFloat
    public let localX: CGFloat
    public let localY: CGFloat
    public let pixelX: CGFloat
    public let pixelY: CGFloat
    public let streamX: CGFloat
    public let streamY: CGFloat
    public let insideVideo: Bool
}

/// Pure deterministic coordinate projection matching `tools/share-live-screens-and-surfaces/do-work/surface_coords.py`.
public enum SurfaceInputCoordMath {
    public static func clamp01(_ value: CGFloat) -> CGFloat {
        guard value.isFinite else { return 0 }
        return min(1, max(0, value))
    }

    public static func computeContainedRect(
        viewerSize: CGSize,
        streamSize: CGSize
    ) -> SurfaceContainedRect {
        let vw = max(1, viewerSize.width)
        let vh = max(1, viewerSize.height)
        let sw = max(1, streamSize.width)
        let sh = max(1, streamSize.height)
        let scale = min(vw / sw, vh / sh)
        let rw = sw * scale
        let rh = sh * scale
        return SurfaceContainedRect(
            offsetX: (vw - rw) / 2,
            offsetY: (vh - rh) / 2,
            renderW: rw,
            renderH: rh,
            scale: scale
        )
    }

    public static func viewerToNormalized(
        point: CGPoint,
        viewerSize: CGSize,
        streamSize: CGSize,
        clamp: Bool = false
    ) -> (u: CGFloat, v: CGFloat, insideVideo: Bool, rect: SurfaceContainedRect) {
        let rect = computeContainedRect(viewerSize: viewerSize, streamSize: streamSize)
        let rawU = (point.x - rect.offsetX) / rect.renderW
        let rawV = (point.y - rect.offsetY) / rect.renderH
        let eps: CGFloat = 1e-9
        let inside = rawU >= -eps && rawU <= 1 + eps && rawV >= -eps && rawV <= 1 + eps
        let u = (clamp || inside) ? clamp01(rawU) : rawU
        let v = (clamp || inside) ? clamp01(rawV) : rawV
        return (u, v, inside, rect)
    }

    public static func normalizedToHost(
        u: CGFloat,
        v: CGFloat,
        bounds: SurfaceCoordBounds,
        clamp: Bool = true
    ) -> SurfaceMappedPoint {
        let nu = clamp ? clamp01(u) : u
        let nv = clamp ? clamp01(v) : v
        let localX = nu * bounds.widthPt
        let localY = nv * bounds.heightPt
        return SurfaceMappedPoint(
            u: nu,
            v: nv,
            screenX: bounds.originX + localX,
            screenY: bounds.originY + localY,
            localX: localX,
            localY: localY,
            pixelX: localX * bounds.backingScale,
            pixelY: localY * bounds.backingScale,
            streamX: nu * bounds.streamW,
            streamY: nv * bounds.streamH,
            insideVideo: u >= 0 && u <= 1 && v >= 0 && v <= 1
        )
    }

    public static func viewerToHost(
        point: CGPoint,
        viewerSize: CGSize,
        bounds: SurfaceCoordBounds,
        clamp: Bool = false
    ) -> SurfaceMappedPoint {
        let norm = viewerToNormalized(
            point: point,
            viewerSize: viewerSize,
            streamSize: CGSize(width: bounds.streamW, height: bounds.streamH),
            clamp: clamp
        )
        let host = normalizedToHost(u: norm.u, v: norm.v, bounds: bounds, clamp: true)
        return SurfaceMappedPoint(
            u: host.u,
            v: host.v,
            screenX: host.screenX,
            screenY: host.screenY,
            localX: host.localX,
            localY: host.localY,
            pixelX: host.pixelX,
            pixelY: host.pixelY,
            streamX: host.streamX,
            streamY: host.streamY,
            insideVideo: norm.insideVideo
        )
    }
}

/// Interactive input event kind forwarded from a surface tile.
public enum SurfaceInputEventKind: String, Codable, Equatable, Sendable {
    case click
    case doubleClick = "double_click"
    case rightClick = "right_click"
    case mouseDown = "mouse_down"
    case mouseUp = "mouse_up"
    case mouseMove = "mouse_move"
    /// The button is down while it moves. `drag` is a whole drag at once.
    case mouseDrag = "mouse_drag"
    case drag
    case scroll
    case keyDown = "key_down"
    case keyUp = "key_up"
    case keyTap = "key_tap"
    case text
}

/// One thing the person does on a picture. `u` and `v` are the spot in it, from 0 to 1.
public struct SurfaceInputEvent: Equatable, Sendable {
    public let kind: SurfaceInputEventKind
    public let u: CGFloat?
    public let v: CGFloat?
    public let u2: CGFloat?
    public let v2: CGFloat?
    public let dx: Int
    public let dy: Int
    public let button: MouseButton
    /// 2 for the second press of a double click.
    public let clicks: Int
    public let key: String?
    public let text: String?
    public let modifiers: [String]

    public init(
        kind: SurfaceInputEventKind,
        u: CGFloat? = nil,
        v: CGFloat? = nil,
        u2: CGFloat? = nil,
        v2: CGFloat? = nil,
        dx: Int = 0,
        dy: Int = 0,
        button: MouseButton = .left,
        clicks: Int = 1,
        key: String? = nil,
        text: String? = nil,
        modifiers: [String] = []
    ) {
        self.kind = kind
        self.u = u
        self.v = v
        self.u2 = u2
        self.v2 = v2
        self.dx = dx
        self.dy = dy
        self.button = kind == .rightClick ? .right : button
        self.clicks = clicks
        self.key = key
        self.text = text
        self.modifiers = modifiers
    }
}

/// Fail-closed access & validation errors raised by `SurfaceInputRouter`.
public enum SurfaceInputAccessError: Error, Equatable, CustomStringConvertible, Sendable {
    case missingCoordinates(kind: String)
    case outsideVideoBounds
    case unsupportedInputTarget(providerID: String)
    case missingKeyOrText(kind: String)
    /// No app's window is at that spot of the picture.
    case nothingThere
    /// An AI is doing something in that app, and didn't finish in time.
    case somebodyActsThere
    /// Remote computer rejected or could not perform the input (e.g., Accessibility not granted or offline).
    case remoteControlFailed(String)

    public var description: String {
        switch self {
        case .missingCoordinates(let kind):
            return "input event '\(kind)' requires normalized (u, v) coordinates"
        case .outsideVideoBounds:
            return "pointer fell outside contained surface video area"
        case .unsupportedInputTarget(let providerID):
            return "surface provider '\(providerID)' does not support interactive input routing"
        case .missingKeyOrText(let kind):
            return "keyboard event '\(kind)' requires non-empty key or text"
        case .nothingThere:
            return "no app's window is at that spot"
        case .somebodyActsThere:
            return "an AI is doing something in that app"
        case .remoteControlFailed(let reason):
            return reason
        }
    }
}

/// One thing the person did on a picture, and the one window on this computer it goes to. Never the system pointer: that is the
/// person's own, and a picture must not move it.
public struct SurfaceRoutedInput: Equatable, Sendable {
    public let window: CGWindowID
    public let pid: pid_t
    public let mappedPoint: SurfaceMappedPoint?
    public let osEvents: [OSEvent]
}

/// Sends what the person does on a picture to the app at that spot. The app they have in front stays there.
public final class SurfaceInputRouter: @unchecked Sendable {
    private let poster: any EventPoster
    private let places: any SurfacePlaces
    private let remoteTransport: (any RemoteSurfaceInputTransport)?
    private let lock = NSLock()
    /// The window last pressed in each picture. A drag and its end go there even when they leave it, and so do the keys.
    private var pressed: [String: CGWindowID] = [:]
    /// The apps the person works in from a picture, and how each goes back to the window it listened to before.
    private var borrowed: [pid_t: @Sendable () -> Void] = [:]
    private let borrowKeys: @Sendable (PlacedWindow) -> AXWindowMover.Keys
    private let appKeys: AppKeys

    public init(poster: any EventPoster, places: any SurfacePlaces = ScreenPlaces(), appKeys: AppKeys = .shared,
                remoteTransport: (any RemoteSurfaceInputTransport)? = nil,
                borrowKeys: @escaping @Sendable (PlacedWindow) -> AXWindowMover.Keys = { AXWindowMover.borrowKeys(for: $0) }) {
        self.poster = poster
        self.places = places
        self.remoteTransport = remoteTransport
        self.borrowKeys = borrowKeys
        self.appKeys = appKeys
    }

    deinit { giveKeysBack() }

    /// Each app listens to its own window again. For when the person leaves the picture.
    public func giveKeysBack() {
        let all = lock.withLock { defer { borrowed = [:] }; return borrowed }
        for (pid, giveBack) in all {
            giveBack()
            appKeys.leave(pid, for: self)
        }
    }

    /// Before the first press or key in an app: from then on it listens to its window in the picture, and no AI acts in it.
    private func takeKeys(for routed: SurfaceRoutedInput) async throws {
        guard routed.osEvents.contains(where: { $0.kind != .mouseMove && $0.kind != .scroll }),
              lock.withLock({ borrowed[routed.pid] == nil }), let window = places.windows().first(where: { $0.windowID == routed.window }) else { return }
        guard await appKeys.take(routed.pid, for: self, isPerson: true, within: 5) else { throw SurfaceInputAccessError.somebodyActsThere }
        let giveBack: @Sendable () -> Void
        switch borrowKeys(window) {
        case .itsAlready: giveBack = {}
        case .borrowed(let back): giveBack = back
        case .notThere:
            appKeys.leave(routed.pid, for: self)
            throw SurfaceInputAccessError.nothingThere
        }
        lock.withLock { borrowed[routed.pid] = giveBack }
    }

    /// Where the picture's screen or window is now, and the windows a click in it can reach, front to back.
    private func stand(_ tile: SurfaceTile) -> (bounds: SurfaceCoordBounds, windows: [PlacedWindow])? {
        let found: (frame: CGRect, windows: [PlacedWindow])?
        if let displayID = tile.displayID {
            found = places.frame(displayID: displayID).map { ($0, places.windows(on: displayID)) }
        } else {
            found = places.windows().first { $0.windowID == tile.windowID }.map { ($0.frame, [$0]) }
        }
        return found.map { place in
            (SurfaceCoordBounds(originX: place.frame.minX, originY: place.frame.minY, widthPt: place.frame.width, heightPt: place.frame.height,
                                streamW: tile.bounds.streamW, streamH: tile.bounds.streamH), place.windows)
        }
    }

    /// Which window it goes to, and what it is there.
    public func translate(_ event: SurfaceInputEvent, tile: SurfaceTile) throws -> SurfaceRoutedInput {
        guard tile.supportsInputRouting else { throw SurfaceInputAccessError.unsupportedInputTarget(providerID: tile.providerID) }
        guard let (bounds, windows) = stand(tile) else { throw SurfaceInputAccessError.nothingThere }
        let flags = Keys.flags(for: event.modifiers)
        var mappedPoint: SurfaceMappedPoint? = nil
        var osEvents: [OSEvent] = []

        switch event.kind {
        case .click, .doubleClick, .rightClick:
            guard let u = event.u, let v = event.v else {
                throw SurfaceInputAccessError.missingCoordinates(kind: event.kind.rawValue)
            }
            let pt = SurfaceInputCoordMath.normalizedToHost(u: u, v: v, bounds: bounds)
            mappedPoint = pt
            let clicks = event.kind == .doubleClick ? 2 : 1
            for clickState in 1...clicks {
                osEvents.append(OSEvent(.mouseDown, x: Double(pt.screenX), y: Double(pt.screenY), button: event.button, clickState: clickState, flags: flags))
                osEvents.append(OSEvent(.mouseUp, x: Double(pt.screenX), y: Double(pt.screenY), button: event.button, clickState: clickState, flags: flags))
            }
        case .mouseDown, .mouseUp, .mouseMove, .mouseDrag:
            guard let u = event.u, let v = event.v else {
                throw SurfaceInputAccessError.missingCoordinates(kind: event.kind.rawValue)
            }
            let pt = SurfaceInputCoordMath.normalizedToHost(u: u, v: v, bounds: bounds)
            mappedPoint = pt
            let kinds: [SurfaceInputEventKind: OSEvent.Kind] = [.mouseDown: .mouseDown, .mouseUp: .mouseUp, .mouseDrag: .mouseDrag]
            osEvents.append(OSEvent(kinds[event.kind] ?? .mouseMove, x: Double(pt.screenX), y: Double(pt.screenY), button: event.button, clickState: event.clicks, flags: flags))
        case .drag:
            guard let u1 = event.u, let v1 = event.v, let u2 = event.u2, let v2 = event.v2 else {
                throw SurfaceInputAccessError.missingCoordinates(kind: event.kind.rawValue)
            }
            let p1 = SurfaceInputCoordMath.normalizedToHost(u: u1, v: v1, bounds: bounds)
            let p2 = SurfaceInputCoordMath.normalizedToHost(u: u2, v: v2, bounds: bounds)
            mappedPoint = p2
            osEvents.append(OSEvent(.mouseDown, x: Double(p1.screenX), y: Double(p1.screenY), button: event.button, clickState: 1, flags: flags))
            osEvents.append(OSEvent(.mouseDrag, x: Double(p2.screenX), y: Double(p2.screenY), button: event.button, clickState: 1, flags: flags))
            osEvents.append(OSEvent(.mouseUp, x: Double(p2.screenX), y: Double(p2.screenY), button: event.button, clickState: 1, flags: flags))
        case .scroll:
            guard let u = event.u, let v = event.v else {
                throw SurfaceInputAccessError.missingCoordinates(kind: event.kind.rawValue)
            }
            let pt = SurfaceInputCoordMath.normalizedToHost(u: u, v: v, bounds: bounds)
            mappedPoint = pt
            osEvents.append(OSEvent(.scroll, x: Double(pt.screenX), y: Double(pt.screenY), flags: flags, dx: event.dx, dy: event.dy))
        case .keyDown, .keyUp, .keyTap:
            guard let key = event.key, !key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw SurfaceInputAccessError.missingKeyOrText(kind: event.kind.rawValue)
            }
            if event.kind == .keyDown || event.kind == .keyTap {
                osEvents.append(OSEvent(.keyDown, key: key, flags: flags))
            }
            if event.kind == .keyUp || event.kind == .keyTap {
                osEvents.append(OSEvent(.keyUp, key: key, flags: flags))
            }
        case .text:
            guard let text = event.text, !text.isEmpty else {
                throw SurfaceInputAccessError.missingKeyOrText(kind: event.kind.rawValue)
            }
            osEvents.append(OSEvent(.unicode, flags: flags, text: text))
        }

        // A click goes to the front window at that spot. Keys have no spot, and a drag has already begun: they go to the window
        // pressed last, or the front one.
        let point = mappedPoint.map { CGPoint(x: $0.screenX, y: $0.screenY) }
        let last = lock.withLock { pressed[tile.surfaceID] }.flatMap { id in windows.first { $0.windowID == id } }
        let stays = point == nil || event.kind == .mouseDrag || event.kind == .mouseUp
        guard let window = (stays ? last : nil) ?? windows.first(where: { w in point.map(w.frame.contains) ?? true }) else {
            throw SurfaceInputAccessError.nothingThere
        }
        if osEvents.contains(where: { $0.kind == .mouseDown }) { lock.withLock { pressed[tile.surfaceID] = window.windowID } }
        return SurfaceRoutedInput(window: window.windowID, pid: window.pid, mappedPoint: mappedPoint, osEvents: osEvents)
    }

    @discardableResult
    public func send(_ event: SurfaceInputEvent, to tile: SurfaceTile) async throws -> SurfaceRoutedInput {
        if let shared = tile.shared {
            guard tile.supportsInputRouting else {
                throw SurfaceInputAccessError.unsupportedInputTarget(providerID: tile.providerID)
            }
            guard let sendControl = shared.sendControlInput else {
                throw SurfaceInputAccessError.remoteControlFailed("Control isn't connected for \(shared.name)")
            }
            let mapped = try validateRemote(event, bounds: tile.bounds)
            try await sendControl(event)
            return SurfaceRoutedInput(window: 0, pid: 0, mappedPoint: mapped, osEvents: [])
        }
        if let computer = tile.computer, !computer.entry.isThisMac {
            guard tile.supportsInputRouting else {
                throw SurfaceInputAccessError.unsupportedInputTarget(providerID: tile.providerID)
            }
            guard let remoteTransport else {
                throw SurfaceInputAccessError.remoteControlFailed("Remote control isn't connected for \(computer.entry.name)")
            }
            let mapped = try validateRemote(event, bounds: tile.bounds)
            try await remoteTransport.send(event, to: computer.id)
            return SurfaceRoutedInput(window: 0, pid: 0, mappedPoint: mapped, osEvents: [])
        }
        let routed = try translate(event, tile: tile)
        try await takeKeys(for: routed)
        for one in routed.osEvents { try poster.post(one, to: .process(routed.pid)) }
        return routed
    }

    private func validateRemote(_ event: SurfaceInputEvent, bounds: SurfaceCoordBounds) throws -> SurfaceMappedPoint? {
        switch event.kind {
        case .click, .doubleClick, .rightClick, .mouseDown, .mouseUp, .mouseMove, .mouseDrag, .scroll:
            guard let u = event.u, let v = event.v else {
                throw SurfaceInputAccessError.missingCoordinates(kind: event.kind.rawValue)
            }
            return SurfaceInputCoordMath.normalizedToHost(u: u, v: v, bounds: bounds)
        case .drag:
            guard let u1 = event.u, let v1 = event.v, let u2 = event.u2, let v2 = event.v2 else {
                throw SurfaceInputAccessError.missingCoordinates(kind: event.kind.rawValue)
            }
            _ = SurfaceInputCoordMath.normalizedToHost(u: u1, v: v1, bounds: bounds)
            return SurfaceInputCoordMath.normalizedToHost(u: u2, v: v2, bounds: bounds)
        case .keyDown, .keyUp, .keyTap:
            guard let key = event.key, !key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw SurfaceInputAccessError.missingKeyOrText(kind: event.kind.rawValue)
            }
            return nil
        case .text:
            guard let text = event.text, !text.isEmpty else {
                throw SurfaceInputAccessError.missingKeyOrText(kind: event.kind.rawValue)
            }
            return nil
        }
    }
}

// MARK: - ONE Host Execution Door for Approved Friend Control (H4 / H6 / H10)

/// Result of executing one `RoomControlInputFrame` through the host's ONE Door.
public enum HostControlExecutionResult: Equatable, Sendable {
    case executed(events: Int)
    case ignoredStaleStopGeneration
    case ignoredNotApproved
    case refusedProtectedTarget(String)
    case invalidEvent(String)
}

/// ONE canonical host-side execution door for approved guest control frames (`room.control.input`, H4).
/// - Checks owner's active controller + `HostControlStopGate` BEFORE every OS event and every `<= 16`-unit typing chunk (H6).
/// - Refuses xDive's own windows (so a guest can never click "Allow" or change settings) and password managers (`H10`).
/// - Tracks held mouse button & keys and releases all synchronously when `stopAll()` fires (`Esc×2` / `Stop`).
public final class HostControlDoor: @unchecked Sendable {
    public static let shared = HostControlDoor()

    public enum Surface: Equatable, Sendable {
        case window(CGWindowID, of: pid_t)
        case display(CGDirectDisplayID)
    }

    public struct Window: Sendable {
        let id: CGWindowID
        let pid: pid_t
        let bounds: CGRect
        let title: String?
        var layer = 0

        var target: PostTarget { .window(id, of: pid, at: bounds) }
    }

    public let stopGate: HostControlStopGate
    private let poster: any EventPoster
    private let windows: @Sendable () -> [Window]?
    private let frontPID: @Sendable () -> pid_t?
    private let focusedWindow: @Sendable (pid_t) -> CGWindowID?
    private let displayBounds: @Sendable (CGDirectDisplayID) -> CGRect?
    private let refusal: @Sendable (pid_t, String?, CGWindowID?) -> String?
    private let lock = NSLock()
    // A service room has its own generation. The local stop gate also applies across room changes.
    private var approval: (controller: ActiveGuestController, surface: Surface, localGeneration: UInt64)?
    private var heldKeys: [(key: String, target: PostTarget)] = []
    private var heldButtons: [MouseButton: (point: CGPoint, target: PostTarget)] = [:]

    public init(
        stopGate: HostControlStopGate = HostControlStopGate(),
        poster: any EventPoster = CGEventPoster(),
        windows: @escaping @Sendable () -> [Window]? = HostControlDoor.liveWindows,
        frontPID: @escaping @Sendable () -> pid_t? = { NSWorkspace.shared.frontmostApplication?.processIdentifier },
        focusedWindow: @escaping @Sendable (pid_t) -> CGWindowID? = HostControlDoor.liveFocusedWindow,
        displayBounds: @escaping @Sendable (CGDirectDisplayID) -> CGRect? = { CGDisplayIsActive($0) != 0 ? CGDisplayBounds($0) : nil },
        refusal: @escaping @Sendable (pid_t, String?, CGWindowID?) -> String? = HostControlDoor.guestRefusal
    ) {
        self.stopGate = stopGate
        self.poster = poster
        self.windows = windows
        self.frontPID = frontPID
        self.focusedWindow = focusedWindow
        self.displayBounds = displayBounds
        self.refusal = refusal
    }

    public func activate(_ controller: ActiveGuestController, on surface: Surface) {
        lock.withLock {
            releaseHeld()
            approval = (controller, surface, stopGate.currentGeneration)
        }
    }

    @discardableResult
    public func stopAll() -> UInt64 {
        lock.withLock {
            approval = nil
            let generation = stopGate.stopAll()
            releaseHeld()
            return generation
        }
    }

    @discardableResult
    public func execute(_ frame: RoomControlInputFrame, now: Date? = nil) -> HostControlExecutionResult {
        let events: [OSEvent]
        switch buildEvents(for: frame) {
        case .success(let built):
            events = built
        case .failure(let err):
            return .invalidEvent(err.reason)
        }

        var posted = 0
        for event in events {
            let result: HostControlExecutionResult = lock.withLock {
                guard let approval else {
                    return stopGate.isStale(frame.stop_generation) ? .ignoredStaleStopGeneration : .ignoredNotApproved
                }
                let active = approval.controller
                guard frame.stop_generation >= active.stopGeneration, !stopGate.isStale(approval.localGeneration) else {
                    return .ignoredStaleStopGeneration
                }
                guard active.roomID == frame.room_id, active.actorID == frame.from_actor, active.surfaceID == frame.surface_id else {
                    return .ignoredNotApproved
                }
                if active.isExpired(at: now ?? Date()) {
                    self.approval = nil
                    releaseHeld()
                    return .ignoredNotApproved
                }
                return post(event, on: approval.surface, combined: events.count > 1)
            }
            guard case .executed(let count) = result else { return result }
            posted += count
        }
        return .executed(events: posted)
    }

    private func post(_ event: OSEvent, on surface: Surface, combined: Bool) -> HostControlExecutionResult {
        do {
            if let x = event.x, let y = event.y {
                let point = CGPoint(x: x, y: y)
                let held = heldButtons[event.button]
                let target: PostTarget
                let caught: String?
                if let windows = windows() {
                    let hit = windows.first { $0.bounds.contains(point) }
                    let why = hit.flatMap { refusal($0.pid, $0.title, $0.id) }
                    switch surface {
                    case .window(let id, let pid):
                        let ordinary = windows.first { (0..<20).contains($0.layer) && $0.bounds.contains(point) }
                        target = ordinary?.target ?? .system
                        caught = why ?? (ordinary?.id == id && ordinary?.pid == pid
                            ? refusal(pid, ordinary?.title, id) : "outside_shared_window")
                        if caught != nil, event.kind == .mouseUp, let held,
                           windows.first(where: { $0.id == id && $0.pid == pid })?.bounds.contains(point) == false {
                            try releaseButton(event.button, held)
                            return .executed(events: 1)
                        }
                    case .display(let id):
                        target = .system
                        caught = why ?? (displayBounds(id)?.contains(point) == true ? nil : "outside_shared_display")
                    }
                } else {
                    return .refusedProtectedTarget("unknown_window")
                }
                if let caught {
                    if combined, event.kind == .mouseDrag || event.kind == .mouseUp, let held {
                        try releaseButton(event.button, held)
                    }
                    return .refusedProtectedTarget(caught)
                }
                if event.kind == .mouseDrag || event.kind == .mouseUp {
                    guard held != nil else { return .invalidEvent("Mouse button is not held") }
                }
                if event.kind == .mouseDown, held != nil { return .invalidEvent("Mouse button is already held") }
                try poster.post(event, to: target)
                switch event.kind {
                case .mouseDown, .mouseDrag:
                    heldButtons[event.button] = (point, target)
                case .mouseUp:
                    heldButtons[event.button] = nil
                default:
                    break
                }
            } else {
                guard let pid = frontPID() else { return .refusedProtectedTarget("unknown_front_app") }
                if let why = refusal(pid, nil, nil) { return .refusedProtectedTarget(why) }
                let target: PostTarget
                switch surface {
                case .display:
                    target = .system
                case .window(let id, let owner):
                    guard pid == owner, focusedWindow(pid) == id, let window = windows()?.first(where: { $0.id == id && $0.pid == pid }),
                          frontPID() == pid else { return .refusedProtectedTarget("shared_window_not_focused") }
                    if let why = refusal(pid, window.title, id) { return .refusedProtectedTarget(why) }
                    target = window.target
                }
                try poster.post(event, to: target)
                if let key = event.key {
                    if event.kind == .keyDown, !heldKeys.contains(where: { $0.key == key }) {
                        heldKeys.append((key, target))
                    } else if event.kind == .keyUp {
                        heldKeys.removeAll { $0.key == key }
                    }
                }
            }
            return .executed(events: 1)
        } catch {
            return .invalidEvent(error.localizedDescription)
        }
    }

    private func releaseButton(_ button: MouseButton, _ held: (point: CGPoint, target: PostTarget)) throws {
        heldButtons[button] = nil
        try poster.post(OSEvent(.mouseUp, x: held.point.x, y: held.point.y, button: button), to: held.target)
    }

    private func releaseHeld() {
        for (button, held) in heldButtons { try? releaseButton(button, held) }
        for (key, target) in heldKeys.reversed() { try? poster.post(OSEvent(.keyUp, key: key), to: target) }
        heldKeys.removeAll()
    }

    private struct BuildError: Error { let reason: String }

    private func buildEvents(for frame: RoomControlInputFrame) -> Result<[OSEvent], BuildError> {
        let flags = Keys.flags(for: frame.modifiers ?? [])
        let button = MouseButton(rawValue: frame.button ?? "left") ?? .left
        let kind = frame.kind.lowercased()

        switch kind {
        case "click", "double_click", "right_click":
            guard let x = frame.screen_x, let y = frame.screen_y else {
                return .failure(BuildError(reason: "Missing coordinates for \(kind)"))
            }
            let effectiveBtn: MouseButton = kind == "right_click" ? .right : button
            let clicks = kind == "double_click" ? 2 : max(1, min(3, frame.clicks ?? 1))
            var out: [OSEvent] = [OSEvent(.mouseMove, x: x, y: y, flags: flags)]
            for n in 1...clicks {
                out.append(OSEvent(.mouseDown, x: x, y: y, button: effectiveBtn, clickState: n, flags: flags))
                out.append(OSEvent(.mouseUp, x: x, y: y, button: effectiveBtn, clickState: n, flags: flags))
            }
            return .success(out)
        case "mouse_down", "mouse_up", "mouse_move", "mouse_drag":
            guard let x = frame.screen_x, let y = frame.screen_y else {
                return .failure(BuildError(reason: "Missing coordinates for \(kind)"))
            }
            let osKind: OSEvent.Kind = switch kind {
            case "mouse_down": .mouseDown
            case "mouse_up": .mouseUp
            case "mouse_drag": .mouseDrag
            default: .mouseMove
            }
            return .success([OSEvent(osKind, x: x, y: y, button: button, clickState: max(1, frame.clicks ?? 1), flags: flags)])
        case "drag":
            guard let x1 = frame.screen_x, let y1 = frame.screen_y, let x2 = frame.screen_x2, let y2 = frame.screen_y2 else {
                return .failure(BuildError(reason: "Missing drag coordinates"))
            }
            return .success([
                OSEvent(.mouseMove, x: x1, y: y1, flags: flags),
                OSEvent(.mouseDown, x: x1, y: y1, button: button, clickState: 1, flags: flags),
                OSEvent(.mouseDrag, x: x2, y: y2, button: button, clickState: 1, flags: flags),
                OSEvent(.mouseUp, x: x2, y: y2, button: button, clickState: 1, flags: flags),
            ])
        case "scroll":
            guard let x = frame.screen_x, let y = frame.screen_y else {
                return .failure(BuildError(reason: "Missing scroll coordinates"))
            }
            return .success([OSEvent(.scroll, x: x, y: y, flags: flags, dx: frame.dx ?? 0, dy: frame.dy ?? 0)])
        case "key_down", "key_up", "key_tap", "key":
            guard let key = frame.key?.trimmingCharacters(in: .whitespacesAndNewlines), !key.isEmpty else {
                return .failure(BuildError(reason: "Missing key"))
            }
            var out: [OSEvent] = []
            if kind == "key_down" || kind == "key_tap" || kind == "key" {
                out.append(OSEvent(.keyDown, key: key, flags: flags))
            }
            if kind == "key_up" || kind == "key_tap" || kind == "key" {
                out.append(OSEvent(.keyUp, key: key, flags: flags))
            }
            return .success(out)
        case "text":
            guard let text = frame.text, !text.isEmpty else {
                return .failure(BuildError(reason: "Missing text"))
            }
            // Chunk at <= 16 UTF-16 units so `Esc×2` halts mid-word (H6).
            let chunks = HostControlSafety.chunkText(text, maxUnits: HostControlSafety.maxRemoteTextChunk)
            return .success(chunks.map { OSEvent(.unicode, flags: flags, text: $0) })
        default:
            return .failure(BuildError(reason: "Unsupported control kind: \(kind)"))
        }
    }

    public static func liveWindows() -> [Window]? {
        guard let rows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
            return nil
        }
        return rows.compactMap { row in
            guard let id = (row[kCGWindowNumber as String] as? NSNumber)?.uint32Value,
                  let pid = (row[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value,
                  let bounds = row[kCGWindowBounds as String] as? [String: Any],
                  let frame = CGRect(dictionaryRepresentation: bounds as CFDictionary),
                  (row[kCGWindowAlpha as String] as? NSNumber)?.doubleValue ?? 1 > 0 else { return nil }
            let layer = (row[kCGWindowLayer as String] as? NSNumber)?.intValue ?? 0
            return Window(id: id, pid: pid, bounds: frame, title: row[kCGWindowName as String] as? String, layer: layer)
        }
    }

    public static func liveFocusedWindow(_ pid: pid_t) -> CGWindowID? {
        let app = AXNode.application(pid: pid)
        AXUIElementSetMessagingTimeout(app.element, 0.1)
        guard let window = app.focused?.node(kAXWindowAttribute) ?? app.node(kAXFocusedWindowAttribute),
              window.pid == pid, let identified = Executor.identify(window), identified.isInView else { return nil }
        return identified.window.wid
    }

    public static func guestRefusal(_ pid: pid_t, _ title: String?, _ id: CGWindowID?) -> String? {
        let target = WindowPolicyTarget.forProcess(pid, windowTitle: title, windowID: id.map { UInt64($0) })
        let decision = WindowPolicyStore.shared.evaluate(target: target, actorScope: "guest")
        return decision.act == .allow ? nil : decision.ruleID ?? "protected_window"
    }
}
