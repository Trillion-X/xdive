import AppKit
import Combine
import CoreGraphics
import Foundation
import ImageIO
import XdiveCore

// MARK: - Unified Surface Tile Contract (Local + Remote WebRTC = Same Actor)

/// WebRTC peer signaling lifecycle state for a remote `webrtc_peer` surface tile.
public enum WebRTCPeerSignalingState: String, Codable, Equatable, Sendable {
    case idle
    case joining
    case offering
    case answering
    case iceGathering = "ice_gathering"
    case connected
    case reconnecting
    case disconnected
    case failed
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

/// Unified live surface tile rendered identically for local humans, local AIs, scripts,
/// and remote WebRTC teammates/computers (zero human-vs-AI or local-vs-remote structural split).
public struct SurfaceTile: Identifiable, Equatable, @unchecked Sendable {
    public let id: String
    public let actor: ActorSeen
    public let providerID: String
    public let locality: String
    public let title: String
    public let computerID: String
    public let roomID: String?
    public let surfaceID: String
    public let displayID: CGDirectDisplayID?
    public let windowID: CGWindowID?
    public let targetPID: pid_t?
    public let feedState: ActorSurfaceFeedState
    public let frameImage: CGImage?
    public let bounds: SurfaceCoordBounds
    public let aclMode: String
    public let supportsInputRouting: Bool
    public let signalingState: WebRTCPeerSignalingState?
    public let frameSeq: Int

    public var isRemoteWebRTC: Bool {
        providerID == "webrtc_peer" || locality == "remote"
    }

    public init(
        id: String,
        actor: ActorSeen,
        providerID: String,
        locality: String,
        title: String,
        computerID: String = "local-mac",
        roomID: String? = nil,
        surfaceID: String? = nil,
        displayID: CGDirectDisplayID? = nil,
        windowID: CGWindowID? = nil,
        targetPID: pid_t? = nil,
        feedState: ActorSurfaceFeedState,
        frameImage: CGImage? = nil,
        bounds: SurfaceCoordBounds = SurfaceCoordBounds(widthPt: 1280, heightPt: 800),
        aclMode: String = "control",
        supportsInputRouting: Bool = true,
        signalingState: WebRTCPeerSignalingState? = nil,
        frameSeq: Int = 0
    ) {
        self.id = id
        self.actor = actor
        self.providerID = providerID
        self.locality = locality
        self.title = title
        self.computerID = computerID
        self.roomID = roomID
        self.surfaceID = surfaceID ?? id
        self.displayID = displayID
        self.windowID = windowID
        self.targetPID = targetPID
        self.feedState = feedState
        self.frameImage = frameImage
        self.bounds = bounds
        self.aclMode = aclMode
        self.supportsInputRouting = supportsInputRouting
        self.signalingState = signalingState
        self.frameSeq = frameSeq
    }

    public static func == (lhs: SurfaceTile, rhs: SurfaceTile) -> Bool {
        lhs.id == rhs.id
            && lhs.actor == rhs.actor
            && lhs.providerID == rhs.providerID
            && lhs.locality == rhs.locality
            && lhs.title == rhs.title
            && lhs.computerID == rhs.computerID
            && lhs.roomID == rhs.roomID
            && lhs.surfaceID == rhs.surfaceID
            && lhs.displayID == rhs.displayID
            && lhs.windowID == rhs.windowID
            && lhs.targetPID == rhs.targetPID
            && lhs.feedState == rhs.feedState
            && lhs.bounds == rhs.bounds
            && lhs.aclMode == rhs.aclMode
            && lhs.supportsInputRouting == rhs.supportsInputRouting
            && lhs.signalingState == rhs.signalingState
            && lhs.frameSeq == rhs.frameSeq
            && (lhs.frameImage === rhs.frameImage)
    }

    /// Build a unified `SurfaceTile` for any local actor from Phase S2 `ActorSurfaceStreamHub` state.
    public static func fromLocal(
        actor: ActorSeen,
        feedState: ActorSurfaceFeedState?,
        frame: ActorSurfaceFrame?,
        attachment: ActorSurfaceAttachment?,
        targetPID: pid_t? = nil,
        bounds: SurfaceCoordBounds? = nil
    ) -> SurfaceTile {
        let resolvedProvider = attachment?.providerID ?? frame?.providerID ?? feedState?.providerID ?? "activity_canvas"
        let resolvedState = feedState ?? ActorSurfaceFeedState(
            actorID: actor.id,
            providerID: resolvedProvider,
            tierID: "live",
            status: .noAttachedSurface(reason: "Live activity view"),
            isIsolatedDesktop: resolvedProvider == "virtual_display"
        )
        let resolvedBounds = bounds ?? SurfaceCoordBounds(
            widthPt: CGFloat(max(1, frame?.width ?? 1280)),
            heightPt: CGFloat(max(1, frame?.height ?? 800)),
            backingScale: 1.0,
            streamW: CGFloat(max(1, frame?.width ?? 1280)),
            streamH: CGFloat(max(1, frame?.height ?? 800))
        )
        let label = attachment?.label ?? frame?.windowTitle ?? frame?.appName ?? ActiveActors.shortName(for: actor.name)
        return SurfaceTile(
            id: "tile:local:\(actor.id)",
            actor: actor,
            providerID: resolvedProvider,
            locality: "local",
            title: label,
            computerID: "local-mac",
            roomID: nil,
            surfaceID: "local:\(actor.id)",
            displayID: attachment?.displayID ?? frame?.displayID,
            windowID: attachment?.windowID ?? (frame?.windowID == 0 ? nil : frame?.windowID),
            targetPID: targetPID,
            feedState: resolvedState,
            frameImage: frame?.image,
            bounds: resolvedBounds,
            aclMode: "control",
            supportsInputRouting: resolvedProvider == "virtual_display" || resolvedProvider == "desktop_independent_window",
            signalingState: nil,
            frameSeq: resolvedState.frameCount
        )
    }

    /// Build a unified `SurfaceTile` for any remote WebRTC peer surface using the exact same `SurfaceTile` contract.
    public static func fromRemoteWebRTC(
        descriptor: RemoteWebRTCSurfaceDescriptor,
        signalingState: WebRTCPeerSignalingState,
        frame: ActorSurfaceFrame?
    ) -> SurfaceTile {
        let actor = ActorSeen(
            id: descriptor.ownerActorID,
            name: descriptor.ownerName,
            voice: nil,
            working_on: descriptor.title,
            speaking: false,
            provider: "webrtc_peer",
            on_call: signalingState == .connected
        )
        let status: ActorSurfaceFeedState.Status
        if let frame {
            status = .streaming(fps: descriptor.fps, width: frame.width, height: frame.height)
        } else if signalingState == .failed || signalingState == .disconnected {
            status = .noAttachedSurface(reason: "Remote peer disconnected")
        } else {
            status = .waitingForFirstFrame
        }
        let feed = ActorSurfaceFeedState(
            actorID: actor.id,
            providerID: "webrtc_peer",
            tierID: "live",
            status: status,
            attachmentLabel: "\(descriptor.computerID) · \(descriptor.title)",
            isIsolatedDesktop: true,
            lastFrameAt: frame?.capturedAt,
            frameCount: descriptor.frameSeq
        )
        return SurfaceTile(
            id: "tile:\(descriptor.roomID):\(descriptor.surfaceID)",
            actor: actor,
            providerID: "webrtc_peer",
            locality: "remote",
            title: descriptor.title,
            computerID: descriptor.computerID,
            roomID: descriptor.roomID,
            surfaceID: descriptor.surfaceID,
            displayID: nil,
            windowID: nil,
            targetPID: nil,
            feedState: feed,
            frameImage: frame?.image,
            bounds: descriptor.bounds,
            aclMode: descriptor.aclMode,
            supportsInputRouting: descriptor.aclMode == "control",
            signalingState: signalingState,
            frameSeq: descriptor.frameSeq
        )
    }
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
    case drag
    case scroll
    case keyDown = "key_down"
    case keyUp = "key_up"
    case keyTap = "key_tap"
    case text
}

/// Normalized interactive input event originating from a tile view or remote peer.
public struct SurfaceInputEvent: Equatable, Sendable {
    public let actorID: String
    public let surfaceID: String
    public let kind: SurfaceInputEventKind
    public let u: CGFloat?
    public let v: CGFloat?
    public let u2: CGFloat?
    public let v2: CGFloat?
    public let dx: Int
    public let dy: Int
    public let button: MouseButton
    public let key: String?
    public let text: String?
    public let modifiers: [String]

    public init(
        actorID: String,
        surfaceID: String,
        kind: SurfaceInputEventKind,
        u: CGFloat? = nil,
        v: CGFloat? = nil,
        u2: CGFloat? = nil,
        v2: CGFloat? = nil,
        dx: Int = 0,
        dy: Int = 0,
        button: MouseButton = .left,
        key: String? = nil,
        text: String? = nil,
        modifiers: [String] = []
    ) {
        self.actorID = actorID
        self.surfaceID = surfaceID
        self.kind = kind
        self.u = u
        self.v = v
        self.u2 = u2
        self.v2 = v2
        self.dx = dx
        self.dy = dy
        self.button = kind == .rightClick ? .right : button
        self.key = key
        self.text = text
        self.modifiers = modifiers
    }
}

/// Explicit, time-bounded, revocable per-session host control approval matching `share-live-screens-and-surfaces`.
public struct SurfaceInputControlApproval: Equatable, Sendable {
    public let actorID: String
    public let approvedBy: String
    public let surfaceID: String?
    public let expiresAt: Date
    public let revoked: Bool

    public init(
        actorID: String,
        approvedBy: String,
        surfaceID: String? = nil,
        expiresAt: Date,
        revoked: Bool = false
    ) {
        self.actorID = actorID
        self.approvedBy = approvedBy
        self.surfaceID = surfaceID
        self.expiresAt = expiresAt
        self.revoked = revoked
    }

    public func isValid(for actorID: String, surfaceID: String, at now: Date = Date()) -> Bool {
        guard !revoked else { return false }
        guard self.actorID == actorID else { return false }
        if let scoped = self.surfaceID, scoped != surfaceID { return false }
        return now <= expiresAt
    }
}

/// Fail-closed access & validation errors raised by `SurfaceInputRouter`.
public enum SurfaceInputAccessError: Error, Equatable, CustomStringConvertible, Sendable {
    case aclRefused(actorID: String, effectiveMode: String)
    case controlApprovalRequired(actorID: String)
    case missingCoordinates(kind: String)
    case outsideVideoBounds
    case unsupportedInputTarget(providerID: String)
    case missingKeyOrText(kind: String)

    public var description: String {
        switch self {
        case .aclRefused(let actorID, let mode):
            return "actor \(actorID) has '\(mode)' access; interactive input routing is refused"
        case .controlApprovalRequired(let actorID):
            return "interactive control for \(actorID) requires active explicit per-session host approval"
        case .missingCoordinates(let kind):
            return "input event '\(kind)' requires normalized (u, v) coordinates"
        case .outsideVideoBounds:
            return "pointer fell outside contained surface video area"
        case .unsupportedInputTarget(let providerID):
            return "surface provider '\(providerID)' does not support interactive input routing"
        case .missingKeyOrText(let kind):
            return "keyboard event '\(kind)' requires non-empty key or text"
        }
    }
}

/// Non-focus-stealing delivery destination for a routed input envelope.
public enum SurfaceInputDeliveryTarget: Equatable, Sendable {
    case virtualDisplay(displayID: CGDirectDisplayID, computerID: String)
    case backgroundWindow(windowID: CGWindowID?, pid: pid_t?, computerID: String)
    case remoteWebRTC(roomID: String, surfaceID: String, dataChannel: String)

    public var deliveryMode: String {
        switch self {
        case .virtualDisplay: return "virtual_display_isolated"
        case .backgroundWindow: return "background_window_pid"
        case .remoteWebRTC: return "remote_webrtc_channel"
        }
    }
}

/// Fully translated, ACL-checked interactive input envelope guaranteed never to steal host foreground focus.
public struct SurfaceRoutedInput: Equatable, Sendable {
    public let surfaceID: String
    public let actorID: String
    public let providerID: String
    public let deliveryTarget: SurfaceInputDeliveryTarget
    public let stealsFocus: Bool
    public let activatesTargetApp: Bool
    public let mappedPoint: SurfaceMappedPoint?
    public let osEvents: [OSEvent]
    public let originalEvent: SurfaceInputEvent

    public init(
        surfaceID: String,
        actorID: String,
        providerID: String,
        deliveryTarget: SurfaceInputDeliveryTarget,
        mappedPoint: SurfaceMappedPoint?,
        osEvents: [OSEvent],
        originalEvent: SurfaceInputEvent
    ) {
        self.surfaceID = surfaceID
        self.actorID = actorID
        self.providerID = providerID
        self.deliveryTarget = deliveryTarget
        self.stealsFocus = false
        self.activatesTargetApp = false
        self.mappedPoint = mappedPoint
        self.osEvents = osEvents
        self.originalEvent = originalEvent
    }
}

/// Injectable dispatcher so interactive routing is tested hermetically without touching real OS input or displays.
public protocol SurfaceInputDispatcher: Sendable {
    func dispatch(_ routed: SurfaceRoutedInput) async throws
}

/// Deterministic in-memory dispatcher recording every routed input envelope (0 OS side effects).
public final class RecordingSurfaceInputDispatcher: SurfaceInputDispatcher, @unchecked Sendable {
    private let lock = NSLock()
    private var _recorded: [SurfaceRoutedInput] = []

    public init() {}

    public var recorded: [SurfaceRoutedInput] {
        lock.withLock { _recorded }
    }

    public func dispatch(_ routed: SurfaceRoutedInput) async throws {
        lock.withLock { _recorded.append(routed) }
    }

    public func clear() {
        lock.withLock { _recorded.removeAll() }
    }
}

/// Non-activating macOS/remote dispatcher: posts background window input via `EventPoster` `.process(pid)`
/// (zero foreground activation / zero focus stealing) and forwards remote WebRTC events over signaling/DataChannel.
public final class NonActivatingSurfaceInputDispatcher: SurfaceInputDispatcher, @unchecked Sendable {
    private let poster: (any EventPoster)?
    private let remoteHandler: (@Sendable (SurfaceRoutedInput) async throws -> Void)?

    public init(
        poster: (any EventPoster)? = nil,
        remoteHandler: (@Sendable (SurfaceRoutedInput) async throws -> Void)? = nil
    ) {
        self.poster = poster
        self.remoteHandler = remoteHandler
    }

    public func dispatch(_ routed: SurfaceRoutedInput) async throws {
        switch routed.deliveryTarget {
        case .backgroundWindow(_, let pid, _):
            guard let pid, let poster else { return }
            for ev in routed.osEvents {
                try poster.post(ev, to: .process(pid))
            }
        case .virtualDisplay:
            // Isolated off-screen virtual display events never activate host foreground windows.
            guard let poster else { return }
            for ev in routed.osEvents {
                try poster.post(ev, to: .system)
            }
        case .remoteWebRTC:
            if let remoteHandler {
                try await remoteHandler(routed)
            }
        }
    }
}

/// ACL-enforcing interactive input router mapping normalized tile events `(u, v)` to target coordinates.
public final class SurfaceInputRouter: @unchecked Sendable {
    private let dispatcher: any SurfaceInputDispatcher

    public init(dispatcher: any SurfaceInputDispatcher = RecordingSurfaceInputDispatcher()) {
        self.dispatcher = dispatcher
    }

    /// Translate and ACL-check one normalized tile event without stealing host foreground focus.
    public func translate(
        _ event: SurfaceInputEvent,
        tile: SurfaceTile,
        peerACLMode: String = "control",
        isOwner: Bool = false,
        approval: SurfaceInputControlApproval? = nil,
        now: Date = Date()
    ) throws -> SurfaceRoutedInput {
        guard tile.supportsInputRouting else {
            throw SurfaceInputAccessError.unsupportedInputTarget(providerID: tile.providerID)
        }

        // Fail-closed ACL check mirroring `share-live-screens-and-surfaces/do-work/capture_bridge.py#evaluate_acl`
        let rank: [String: Int] = ["view": 1, "draw": 2, "control": 3]
        let peerRank = rank[peerACLMode.lowercased()] ?? 0
        let surfaceRank = rank[tile.aclMode.lowercased()] ?? 0
        let owner = isOwner || (event.actorID == tile.actor.id && !tile.isRemoteWebRTC)
        let effectiveMode: String
        if owner {
            effectiveMode = "control"
        } else if peerRank == 0 || surfaceRank == 0 {
            throw SurfaceInputAccessError.aclRefused(actorID: event.actorID, effectiveMode: "unknown")
        } else {
            effectiveMode = peerRank <= surfaceRank ? peerACLMode.lowercased() : tile.aclMode.lowercased()
        }

        guard effectiveMode == "control" else {
            throw SurfaceInputAccessError.aclRefused(actorID: event.actorID, effectiveMode: effectiveMode)
        }
        if !owner {
            guard let approval, approval.isValid(for: event.actorID, surfaceID: tile.surfaceID, at: now) else {
                throw SurfaceInputAccessError.controlApprovalRequired(actorID: event.actorID)
            }
        }

        let flags = Keys.flags(for: event.modifiers)
        var mappedPoint: SurfaceMappedPoint? = nil
        var osEvents: [OSEvent] = []

        switch event.kind {
        case .click, .doubleClick, .rightClick:
            guard let u = event.u, let v = event.v else {
                throw SurfaceInputAccessError.missingCoordinates(kind: event.kind.rawValue)
            }
            let pt = SurfaceInputCoordMath.normalizedToHost(u: u, v: v, bounds: tile.bounds)
            mappedPoint = pt
            let clicks = event.kind == .doubleClick ? 2 : 1
            for clickState in 1...clicks {
                osEvents.append(OSEvent(.mouseDown, x: Double(pt.screenX), y: Double(pt.screenY), button: event.button, clickState: clickState, flags: flags))
                osEvents.append(OSEvent(.mouseUp, x: Double(pt.screenX), y: Double(pt.screenY), button: event.button, clickState: clickState, flags: flags))
            }
        case .mouseDown, .mouseUp, .mouseMove:
            guard let u = event.u, let v = event.v else {
                throw SurfaceInputAccessError.missingCoordinates(kind: event.kind.rawValue)
            }
            let pt = SurfaceInputCoordMath.normalizedToHost(u: u, v: v, bounds: tile.bounds)
            mappedPoint = pt
            let k: OSEvent.Kind = event.kind == .mouseDown ? .mouseDown : (event.kind == .mouseUp ? .mouseUp : .mouseMove)
            osEvents.append(OSEvent(k, x: Double(pt.screenX), y: Double(pt.screenY), button: event.button, clickState: 1, flags: flags))
        case .drag:
            guard let u1 = event.u, let v1 = event.v, let u2 = event.u2, let v2 = event.v2 else {
                throw SurfaceInputAccessError.missingCoordinates(kind: event.kind.rawValue)
            }
            let p1 = SurfaceInputCoordMath.normalizedToHost(u: u1, v: v1, bounds: tile.bounds)
            let p2 = SurfaceInputCoordMath.normalizedToHost(u: u2, v: v2, bounds: tile.bounds)
            mappedPoint = p2
            osEvents.append(OSEvent(.mouseDown, x: Double(p1.screenX), y: Double(p1.screenY), button: event.button, clickState: 1, flags: flags))
            osEvents.append(OSEvent(.mouseDrag, x: Double(p2.screenX), y: Double(p2.screenY), button: event.button, clickState: 1, flags: flags))
            osEvents.append(OSEvent(.mouseUp, x: Double(p2.screenX), y: Double(p2.screenY), button: event.button, clickState: 1, flags: flags))
        case .scroll:
            guard let u = event.u, let v = event.v else {
                throw SurfaceInputAccessError.missingCoordinates(kind: event.kind.rawValue)
            }
            let pt = SurfaceInputCoordMath.normalizedToHost(u: u, v: v, bounds: tile.bounds)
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

        let target: SurfaceInputDeliveryTarget
        if tile.isRemoteWebRTC {
            target = .remoteWebRTC(
                roomID: tile.roomID ?? "unknown-room",
                surfaceID: tile.surfaceID,
                dataChannel: "xdive-control"
            )
        } else if tile.providerID == "virtual_display", let did = tile.displayID {
            target = .virtualDisplay(displayID: did, computerID: tile.computerID)
        } else {
            target = .backgroundWindow(windowID: tile.windowID, pid: tile.targetPID, computerID: tile.computerID)
        }

        return SurfaceRoutedInput(
            surfaceID: tile.surfaceID,
            actorID: event.actorID,
            providerID: tile.providerID,
            deliveryTarget: target,
            mappedPoint: mappedPoint,
            osEvents: osEvents,
            originalEvent: event
        )
    }

    /// Translate, verify ACL, and dispatch one interactive event via the configured non-focus-stealing dispatcher.
    @discardableResult
    public func routeAndDispatch(
        _ event: SurfaceInputEvent,
        tile: SurfaceTile,
        peerACLMode: String = "control",
        isOwner: Bool = false,
        approval: SurfaceInputControlApproval? = nil,
        now: Date = Date()
    ) async throws -> SurfaceRoutedInput {
        let routed = try translate(
            event,
            tile: tile,
            peerACLMode: peerACLMode,
            isOwner: isOwner,
            approval: approval,
            now: now
        )
        try await dispatcher.dispatch(routed)
        return routed
    }
}

// MARK: - Remote WebRTC Peer Tile Bridge (`signal_server.mjs` HTTP/SSE Glue + Remote Frame Binding)

/// Decoded remote surface descriptor advertised by a `signal_server.mjs` room snapshot.
public struct RemoteWebRTCSurfaceDescriptor: Equatable, Sendable {
    public let roomID: String
    public let surfaceID: String
    public let ownerActorID: String
    public let ownerName: String
    public let computerID: String
    public let title: String
    public let aclMode: String
    public let fps: Double
    public let bounds: SurfaceCoordBounds
    public let frameSeq: Int

    public init(
        roomID: String,
        surfaceID: String,
        ownerActorID: String,
        ownerName: String? = nil,
        computerID: String = "remote-computer",
        title: String,
        aclMode: String = "draw",
        fps: Double = 30.0,
        bounds: SurfaceCoordBounds = SurfaceCoordBounds(widthPt: 1280, heightPt: 800),
        frameSeq: Int = 0
    ) {
        self.roomID = roomID
        self.surfaceID = surfaceID
        self.ownerActorID = ownerActorID
        self.ownerName = ownerName ?? ownerActorID
        self.computerID = computerID
        self.title = title
        self.aclMode = aclMode
        self.fps = fps
        self.bounds = bounds
        self.frameSeq = frameSeq
    }
}

/// Injectable transport for connecting `RemoteWebRTCSurfaceBridge` to `signal_server.mjs` or a mock in tests.
public protocol RemoteSurfaceSignalingTransport: Sendable {
    func joinRoom(signalURL: URL, roomID: String, token: String) async throws -> [RemoteWebRTCSurfaceDescriptor]
    func fetchFrameData(signalURL: URL, roomID: String, surfaceID: String, token: String) async throws -> (data: Data, seq: Int)?
    func sendOffer(signalURL: URL, roomID: String, token: String, sdp: String, surfaceID: String?) async throws
    func sendAnswer(signalURL: URL, roomID: String, token: String, sdp: String, surfaceID: String?) async throws
    func sendICECandidate(signalURL: URL, roomID: String, token: String, candidateJSON: String, surfaceID: String?) async throws
    func sendInputEvent(signalURL: URL, roomID: String, token: String, routed: SurfaceRoutedInput) async throws
}

/// Production `URLSession` transport speaking the exact `tools/share-live-screens-and-surfaces/do-work/signal_server.mjs` contract.
public final class URLSessionRemoteSurfaceSignalingTransport: RemoteSurfaceSignalingTransport, @unchecked Sendable {
    private let session: URLSession

    public init(session: URLSession = .shared) {
        self.session = session
    }

    public func joinRoom(signalURL: URL, roomID: String, token: String) async throws -> [RemoteWebRTCSurfaceDescriptor] {
        let url = signalURL.appendingPathComponent("rooms").appendingPathComponent(roomID).appendingPathComponent("join")
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        req.httpBody = Data("{}".utf8)
        let (data, _) = try await session.data(for: req)
        return Self.parseSurfaces(from: data, roomID: roomID)
    }

    public func fetchFrameData(signalURL: URL, roomID: String, surfaceID: String, token: String) async throws -> (data: Data, seq: Int)? {
        let url = signalURL
            .appendingPathComponent("rooms")
            .appendingPathComponent(roomID)
            .appendingPathComponent("frames")
            .appendingPathComponent(surfaceID)
        var req = URLRequest(url: url)
        req.httpMethod = "GET"
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        let (data, response) = try await session.data(for: req)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200, !data.isEmpty else {
            return nil
        }
        let seq = Int(http.value(forHTTPHeaderField: "x-surface-seq") ?? "1") ?? 1
        return (data, seq)
    }

    public func sendOffer(signalURL: URL, roomID: String, token: String, sdp: String, surfaceID: String?) async throws {
        var payload: [String: Any] = ["sdp": sdp]
        if let surfaceID { payload["surface_id"] = surfaceID }
        try await postJSON(signalURL: signalURL, roomID: roomID, endpoint: "offer", token: token, payload: payload)
    }

    public func sendAnswer(signalURL: URL, roomID: String, token: String, sdp: String, surfaceID: String?) async throws {
        var payload: [String: Any] = ["sdp": sdp]
        if let surfaceID { payload["surface_id"] = surfaceID }
        try await postJSON(signalURL: signalURL, roomID: roomID, endpoint: "answer", token: token, payload: payload)
    }

    public func sendICECandidate(signalURL: URL, roomID: String, token: String, candidateJSON: String, surfaceID: String?) async throws {
        var payload: [String: Any] = ["candidate": candidateJSON]
        if let surfaceID { payload["surface_id"] = surfaceID }
        try await postJSON(signalURL: signalURL, roomID: roomID, endpoint: "ice", token: token, payload: payload)
    }

    public func sendInputEvent(signalURL: URL, roomID: String, token: String, routed: SurfaceRoutedInput) async throws {
        let ev = routed.originalEvent
        var payload: [String: Any] = [
            "surface_id": routed.surfaceID,
            "kind": ev.kind.rawValue,
            "button": ev.button.rawValue,
            "modifiers": ev.modifiers,
            "dx": ev.dx,
            "dy": ev.dy,
        ]
        if let u = ev.u, let v = ev.v {
            payload["u"] = Double(u)
            payload["v"] = Double(v)
        }
        if let u2 = ev.u2, let v2 = ev.v2 {
            payload["u1"] = Double(ev.u ?? 0)
            payload["v1"] = Double(ev.v ?? 0)
            payload["u2"] = Double(u2)
            payload["v2"] = Double(v2)
        }
        if let key = ev.key { payload["key"] = key }
        if let text = ev.text { payload["text"] = text }
        try await postJSON(signalURL: signalURL, roomID: roomID, endpoint: "input", token: token, payload: payload)
    }

    private func postJSON(signalURL: URL, roomID: String, endpoint: String, token: String, payload: [String: Any]) async throws {
        let url = signalURL.appendingPathComponent("rooms").appendingPathComponent(roomID).appendingPathComponent(endpoint)
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        req.httpBody = try JSONSerialization.data(withJSONObject: payload)
        _ = try await session.data(for: req)
    }

    static func parseSurfaces(from data: Data, roomID: String) -> [RemoteWebRTCSurfaceDescriptor] {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let snapshot = root["snapshot"] as? [String: Any],
              let list = snapshot["surfaces"] as? [[String: Any]] else {
            return []
        }
        return list.compactMap { row in
            guard let surfaceID = row["surface_id"] as? String else { return nil }
            let owner = (row["owner_actor"] as? String) ?? "remote-peer"
            let rawBounds = row["bounds"] as? [String: Any] ?? [:]
            let bounds = SurfaceCoordBounds(
                originX: CGFloat((rawBounds["origin_x"] as? NSNumber)?.doubleValue ?? 0),
                originY: CGFloat((rawBounds["origin_y"] as? NSNumber)?.doubleValue ?? 0),
                widthPt: CGFloat((rawBounds["width_pt"] as? NSNumber)?.doubleValue ?? (row["width"] as? NSNumber)?.doubleValue ?? 1280),
                heightPt: CGFloat((rawBounds["height_pt"] as? NSNumber)?.doubleValue ?? (row["height"] as? NSNumber)?.doubleValue ?? 800),
                backingScale: CGFloat((rawBounds["backing_scale"] as? NSNumber)?.doubleValue ?? 1.0),
                streamW: CGFloat((rawBounds["stream_w"] as? NSNumber)?.doubleValue ?? (row["width"] as? NSNumber)?.doubleValue ?? 1280),
                streamH: CGFloat((rawBounds["stream_h"] as? NSNumber)?.doubleValue ?? (row["height"] as? NSNumber)?.doubleValue ?? 800)
            )
            return RemoteWebRTCSurfaceDescriptor(
                roomID: roomID,
                surfaceID: surfaceID,
                ownerActorID: owner,
                ownerName: (row["owner_name"] as? String) ?? owner,
                computerID: (row["computer_id"] as? String) ?? "remote-computer",
                title: (row["title"] as? String) ?? surfaceID,
                aclMode: (row["acl_mode"] as? String) ?? "draw",
                fps: (row["fps"] as? NSNumber)?.doubleValue ?? 30.0,
                bounds: bounds,
                frameSeq: (row["frame_seq"] as? NSNumber)?.intValue ?? 0
            )
        }
    }
}

/// Manages remote WebRTC peer room bindings and decodes incoming frames into unified `SurfaceTile` items.
@MainActor
public final class RemoteWebRTCSurfaceBridge: ObservableObject {
    @Published public private(set) var signalingState: WebRTCPeerSignalingState = .idle
    @Published public private(set) var descriptors: [String: RemoteWebRTCSurfaceDescriptor] = [:]
    @Published public private(set) var frames: [String: ActorSurfaceFrame] = [:]
    @Published public private(set) var remoteTiles: [SurfaceTile] = []

    private let transport: any RemoteSurfaceSignalingTransport
    private var activeRoom: (signalURL: URL, roomID: String, token: String)?

    public init(transport: any RemoteSurfaceSignalingTransport = URLSessionRemoteSurfaceSignalingTransport()) {
        self.transport = transport
    }

    public func connect(signalURL: URL, roomID: String, token: String) async throws {
        signalingState = .joining
        activeRoom = (signalURL, roomID, token)
        do {
            let discovered = try await transport.joinRoom(signalURL: signalURL, roomID: roomID, token: token)
            descriptors = Dictionary(uniqueKeysWithValues: discovered.map { ($0.surfaceID, $0) })
            signalingState = .connected
            rebuildTiles()
        } catch {
            signalingState = .failed
            rebuildTiles()
            throw error
        }
    }

    /// Ingest a raw JPEG/PNG frame payload pushed by WebRTC or HTTP frame-relay fallback.
    @discardableResult
    public func ingestEncodedFrame(data: Data, surfaceID: String, seq: Int? = nil) -> ActorSurfaceFrame? {
        guard let cgImage = Self.decodeCGImage(from: data) else { return nil }
        return ingestFrameImage(cgImage, surfaceID: surfaceID, seq: seq)
    }

    /// Bind an already-decoded `CGImage` from a remote WebRTC video track directly into the tile feed.
    @discardableResult
    public func ingestFrameImage(_ image: CGImage, surfaceID: String, seq: Int? = nil) -> ActorSurfaceFrame? {
        guard let desc = descriptors[surfaceID] else { return nil }
        let nextSeq = seq ?? (desc.frameSeq + 1)
        let updatedDesc = RemoteWebRTCSurfaceDescriptor(
            roomID: desc.roomID,
            surfaceID: desc.surfaceID,
            ownerActorID: desc.ownerActorID,
            ownerName: desc.ownerName,
            computerID: desc.computerID,
            title: desc.title,
            aclMode: desc.aclMode,
            fps: desc.fps,
            bounds: desc.bounds,
            frameSeq: nextSeq
        )
        descriptors[surfaceID] = updatedDesc
        let frame = ActorSurfaceFrame(
            actorID: updatedDesc.ownerActorID,
            providerID: "webrtc_peer",
            image: image,
            appName: updatedDesc.computerID,
            windowTitle: updatedDesc.title,
            windowID: 0,
            displayID: nil,
            capturedAt: Date(),
            isIsolatedSurface: true
        )
        frames[surfaceID] = frame
        if signalingState != .connected {
            signalingState = .connected
        }
        rebuildTiles()
        return frame
    }

    /// Poll one fresh frame over the room's `/frames/:surfaceId` endpoint (fallback when direct WebRTC media track is absent).
    @discardableResult
    public func refreshFrame(surfaceID: String) async throws -> ActorSurfaceFrame? {
        guard let room = activeRoom else { return nil }
        guard let fetched = try await transport.fetchFrameData(
            signalURL: room.signalURL,
            roomID: room.roomID,
            surfaceID: surfaceID,
            token: room.token
        ) else {
            return nil
        }
        return ingestEncodedFrame(data: fetched.data, surfaceID: surfaceID, seq: fetched.seq)
    }

    /// Forward an ACL-checked interactive input envelope over signaling `/input` to the remote peer's host.
    public func forwardInput(_ routed: SurfaceRoutedInput) async throws {
        guard let room = activeRoom else { return }
        try await transport.sendInputEvent(
            signalURL: room.signalURL,
            roomID: room.roomID,
            token: room.token,
            routed: routed
        )
    }

    public func disconnect() {
        activeRoom = nil
        signalingState = .disconnected
        rebuildTiles()
    }

    private func rebuildTiles() {
        remoteTiles = descriptors.values
            .sorted { $0.surfaceID < $1.surfaceID }
            .map { desc in
                SurfaceTile.fromRemoteWebRTC(
                    descriptor: desc,
                    signalingState: signalingState,
                    frame: frames[desc.surfaceID]
                )
            }
    }

    public static func decodeCGImage(from data: Data) -> CGImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        return CGImageSourceCreateImageAtIndex(source, 0, nil)
    }
}
