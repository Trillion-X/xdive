import AppKit
import Combine
import CoreGraphics
import CoreImage
import CoreMedia
import CoreVideo
import CryptoKit
import Foundation
import ImageIO
import ObjectiveC.runtime
import ScreenCaptureKit
import UniformTypeIdentifiers
import XdiveCore

// MARK: - Off-Screen Virtual Display Specification & Runtime Bridge (Phase S2)

/// Configuration for an isolated off-screen virtual display owned by one actor.
/// Creating a virtual display via `CGVirtualDisplay` does not activate any application,
/// move the user's pointer, or steal focus from the user's active desktop/browser/editor.
public struct VirtualDisplaySpec: Equatable, Hashable, Codable, Sendable {
    public let name: String
    public let width: UInt32
    public let height: UInt32
    public let refreshRate: Double
    public let hiDPI: Bool
    public let serialNumber: UInt32
    public let vendorID: UInt32
    public let productID: UInt32

    public init(
        name: String,
        width: UInt32 = 1280,
        height: UInt32 = 800,
        refreshRate: Double = 60.0,
        hiDPI: Bool = false,
        serialNumber: UInt32 = 1,
        vendorID: UInt32 = 0x5844, // "XD"
        productID: UInt32 = 0x5332 // "S2"
    ) {
        self.name = name
        self.width = max(640, width)
        self.height = max(480, height)
        self.refreshRate = max(30.0, refreshRate)
        self.hiDPI = hiDPI
        self.serialNumber = max(1, serialNumber)
        self.vendorID = vendorID
        self.productID = productID
    }

    /// Deterministic per-actor virtual display specification so macOS preserves layout cleanly.
    public static func forActor(_ actor: ActorSeen, width: UInt32 = 1280, height: UInt32 = 800) -> VirtualDisplaySpec {
        let short = ActiveActors.shortName(for: actor.name)
        let label = short.isEmpty ? "Actor" : short
        let serial = deterministicSerial(for: actor.id)
        return VirtualDisplaySpec(
            name: "xdive · \(label)",
            width: width,
            height: height,
            refreshRate: 60.0,
            hiDPI: false,
            serialNumber: serial
        )
    }

    /// Stable FNV-1a 32-bit serial derived from `actorID` (non-zero).
    public static func deterministicSerial(for actorID: String) -> UInt32 {
        var hash: UInt32 = 2166136261
        for byte in actorID.utf8 {
            hash ^= UInt32(byte)
            hash = hash &* 16777619
        }
        return hash == 0 ? 1 : hash
    }
}

/// Live handle owning an allocated off-screen virtual display.
/// Releasing the handle (or calling `invalidate()`) releases the underlying `CGVirtualDisplay`
/// so WindowServer immediately tears it down with zero orphan displays.
public final class VirtualDisplayHandle: @unchecked Sendable {
    public let actorID: String
    public let displayID: CGDirectDisplayID
    public let spec: VirtualDisplaySpec
    public let createdAt: Date

    private let lock = NSLock()
    private var retainedObject: AnyObject?
    private var _isActive: Bool = true

    public var isActive: Bool {
        lock.lock()
        defer { lock.unlock() }
        return _isActive
    }

    public init(
        actorID: String,
        displayID: CGDirectDisplayID,
        spec: VirtualDisplaySpec,
        retainedObject: AnyObject? = nil,
        createdAt: Date = Date()
    ) {
        self.actorID = actorID
        self.displayID = displayID
        self.spec = spec
        self.retainedObject = retainedObject
        self.createdAt = createdAt
    }

    public func invalidate() {
        lock.lock()
        _isActive = false
        retainedObject = nil
        lock.unlock()
    }
}

/// Abstract virtual display allocator so unit tests run hermetically without mutating real OS displays.
public protocol VirtualDisplayBackend: Sendable {
    var isAvailable: Bool { get }
    func createDisplay(actorID: String, spec: VirtualDisplaySpec, onTerminated: (@Sendable () -> Void)?) -> VirtualDisplayHandle?
    func destroyDisplay(_ handle: VirtualDisplayHandle)
}

public enum AIDesktops {
    /// Whether AIs get desktops in this version: the one line in `ai-desktops.json`, which the service reads too. While it says no,
    /// no screen is ever made, whoever asks.
    public static let areOn: Bool = {
        struct Switch: Decodable { let are_on: Bool }
        return ThemeTokens.loadBundledJSON(named: "ai-desktops").flatMap { try? JSONDecoder().decode(Switch.self, from: $0) }?.are_on == true
    }()
}

/// Safe dynamic Objective-C runtime bridge to macOS `CGVirtualDisplay` APIs.
/// Zero private header imports, zero focus stealing, and clean ARC ownership of every created display.
public final class CoreGraphicsVirtualDisplayBackend: VirtualDisplayBackend, @unchecked Sendable {
    public static let shared = CoreGraphicsVirtualDisplayBackend()

    private let queue = DispatchQueue(label: "ai.xdive.virtual-display", qos: .utility)

    public init() {}

    public var isAvailable: Bool {
        AIDesktops.areOn
            && NSClassFromString("CGVirtualDisplay") != nil
            && NSClassFromString("CGVirtualDisplayDescriptor") != nil
            && NSClassFromString("CGVirtualDisplaySettings") != nil
            && NSClassFromString("CGVirtualDisplayMode") != nil
    }

    public func createDisplay(
        actorID: String,
        spec: VirtualDisplaySpec,
        onTerminated: (@Sendable () -> Void)? = nil
    ) -> VirtualDisplayHandle? {
        guard isAvailable, let descriptorClass: AnyClass = NSClassFromString("CGVirtualDisplayDescriptor"),
              let settingsClass: AnyClass = NSClassFromString("CGVirtualDisplaySettings"),
              let modeClass: AnyClass = NSClassFromString("CGVirtualDisplayMode"),
              let displayClass: AnyClass = NSClassFromString("CGVirtualDisplay") else {
            return nil
        }

        guard let descriptor = Self.allocAndInit(descriptorClass) else { return nil }
        Self.setUInt32(descriptor, selector: "setVendorID:", value: spec.vendorID)
        Self.setUInt32(descriptor, selector: "setProductID:", value: spec.productID)
        if !Self.setUInt32(descriptor, selector: "setSerialNumber:", value: spec.serialNumber) {
            Self.setUInt32(descriptor, selector: "setSerialNum:", value: spec.serialNumber)
        }
        Self.setObject(descriptor, selector: "setName:", value: spec.name as NSString)
        Self.setUInt32(descriptor, selector: "setMaxPixelsWide:", value: spec.width)
        Self.setUInt32(descriptor, selector: "setMaxPixelsHigh:", value: spec.height)

        // ~110 PPI virtual physical dimensions for natural macOS point sizing.
        let widthMm = Double(spec.width) / 110.0 * 25.4
        let heightMm = Double(spec.height) / 110.0 * 25.4
        Self.setCGSize(descriptor, selector: "setSizeInMillimeters:", value: CGSize(width: widthMm, height: heightMm))
        Self.setCGPoint(descriptor, selector: "setRedPrimary:", value: CGPoint(x: 0.64, y: 0.33))
        Self.setCGPoint(descriptor, selector: "setGreenPrimary:", value: CGPoint(x: 0.30, y: 0.60))
        Self.setCGPoint(descriptor, selector: "setBluePrimary:", value: CGPoint(x: 0.15, y: 0.06))
        Self.setCGPoint(descriptor, selector: "setWhitePoint:", value: CGPoint(x: 0.3127, y: 0.3290))
        Self.setObject(descriptor, selector: "setQueue:", value: queue)

        if let onTerminated {
            let block: @convention(block) (AnyObject, AnyObject?) -> Void = { _, _ in
                onTerminated()
            }
            Self.setBlock(descriptor, selector: "setTerminationHandler:", block: block as AnyObject)
        }

        guard let mode = Self.createMode(
            modeClass: modeClass,
            width: spec.width,
            height: spec.height,
            refreshRate: spec.refreshRate
        ) else {
            return nil
        }

        guard let settings = Self.allocAndInit(settingsClass) else { return nil }
        Self.setUInt32(settings, selector: "setHiDPI:", value: spec.hiDPI ? 1 : 0)
        Self.setObject(settings, selector: "setModes:", value: [mode] as NSArray)

        guard let display = Self.createVirtualDisplay(displayClass: displayClass, descriptor: descriptor) else {
            return nil
        }

        guard Self.applySettings(display: display, settings: settings) else {
            return nil
        }

        let displayID = Self.getDisplayID(display: display)
        guard displayID != 0 else {
            return nil
        }

        // Explicitly position the virtual display off-screen to the left of Display 1 (`right_edge <= 0`)
        // without overlapping any existing virtual display so windows placed on it can NEVER touch Display 1.
        let existingBounds = Self.onlineDisplayBounds(excluding: displayID)
        let origin = Self.offscreenOrigin(for: spec, existingBounds: existingBounds)
        _ = Self.positionDisplayOffscreen(displayID: displayID, originX: origin.x, originY: origin.y)

        return VirtualDisplayHandle(
            actorID: actorID,
            displayID: displayID,
            spec: spec,
            retainedObject: display
        )
    }

    /// Deterministic off-screen origin placing a virtual display strictly to the left of Display 1
    /// (`right_edge = originX + width <= 0`) so windows placed on it can never touch Display 1.
    public static func offscreenOrigin(for spec: VirtualDisplaySpec) -> (x: Int32, y: Int32) {
        offscreenOrigin(for: spec, existingBounds: [])
    }

    /// Deterministic off-screen origin stacking additional virtual displays strictly to the left of
    /// both Display 1 (`x = 0`) and any existing negative-origin virtual displays (`right_edge <= 0`).
    public static func offscreenOrigin(
        for spec: VirtualDisplaySpec,
        existingBounds: [CGRect]
    ) -> (x: Int32, y: Int32) {
        let leftmost = existingBounds.reduce(CGFloat(0)) { acc, rect in
            min(acc, rect.minX)
        }
        let anchorX = Int32(floor(leftmost))
        return (anchorX - Int32(spec.width), 0)
    }

    private static func onlineDisplayBounds(excluding displayID: CGDirectDisplayID) -> [CGRect] {
        var ids = [CGDirectDisplayID](repeating: 0, count: 32)
        var count: UInt32 = 0
        guard CGGetOnlineDisplayList(UInt32(ids.count), &ids, &count) == .success else {
            return []
        }
        return ids.prefix(Int(count))
            .filter { $0 != displayID }
            .map { CGDisplayBounds($0) }
    }

    /// Configures `displayID`'s Quartz origin via `CGConfigureDisplayOrigin` without stealing focus.
    @discardableResult
    public static func positionDisplayOffscreen(
        displayID: CGDirectDisplayID,
        originX: Int32,
        originY: Int32 = 0
    ) -> Bool {
        var config: CGDisplayConfigRef?
        guard CGBeginDisplayConfiguration(&config) == .success, let cfg = config else {
            return false
        }
        let err = CGConfigureDisplayOrigin(cfg, displayID, originX, originY)
        guard err == .success else {
            CGCancelDisplayConfiguration(cfg)
            return false
        }
        return CGCompleteDisplayConfiguration(cfg, .forSession) == .success
    }

    public func destroyDisplay(_ handle: VirtualDisplayHandle) {
        handle.invalidate()
    }

    // MARK: - Typed ObjC Runtime Helpers

    private typealias AllocIMP = @convention(c) (AnyClass, Selector) -> Unmanaged<AnyObject>?
    private typealias InitIMP = @convention(c) (Unmanaged<AnyObject>, Selector) -> Unmanaged<AnyObject>?
    private typealias InitWithObjectIMP = @convention(c) (Unmanaged<AnyObject>, Selector, AnyObject) -> Unmanaged<AnyObject>?
    private typealias InitModeIMP = @convention(c) (Unmanaged<AnyObject>, Selector, UInt32, UInt32, Double) -> Unmanaged<AnyObject>?
    private typealias SetUInt32IMP = @convention(c) (AnyObject, Selector, UInt32) -> Void
    private typealias SetObjectIMP = @convention(c) (AnyObject, Selector, AnyObject) -> Void
    private typealias SetCGSizeIMP = @convention(c) (AnyObject, Selector, CGSize) -> Void
    private typealias SetCGPointIMP = @convention(c) (AnyObject, Selector, CGPoint) -> Void
    private typealias ApplySettingsIMP = @convention(c) (AnyObject, Selector, AnyObject) -> Bool
    private typealias GetUInt32IMP = @convention(c) (AnyObject, Selector) -> UInt32

    private static func allocRaw(_ cls: AnyClass) -> Unmanaged<AnyObject>? {
        let sel = NSSelectorFromString("alloc")
        guard let meta: AnyClass = object_getClass(cls),
              let imp = class_getMethodImplementation(meta, sel) else {
            return nil
        }
        let fn = unsafeBitCast(imp, to: AllocIMP.self)
        return fn(cls, sel)
    }

    private static func allocAndInit(_ cls: AnyClass) -> AnyObject? {
        guard let raw = allocRaw(cls) else { return nil }
        let sel = NSSelectorFromString("init")
        guard let imp = class_getMethodImplementation(cls, sel) else {
            raw.release()
            return nil
        }
        let fn = unsafeBitCast(imp, to: InitIMP.self)
        return fn(raw, sel)?.takeRetainedValue()
    }

    private static func createMode(modeClass: AnyClass, width: UInt32, height: UInt32, refreshRate: Double) -> AnyObject? {
        guard let raw = allocRaw(modeClass) else { return nil }
        let sel = NSSelectorFromString("initWithWidth:height:refreshRate:")
        guard let imp = class_getMethodImplementation(modeClass, sel) else {
            raw.release()
            return nil
        }
        let fn = unsafeBitCast(imp, to: InitModeIMP.self)
        return fn(raw, sel, width, height, refreshRate)?.takeRetainedValue()
    }

    private static func createVirtualDisplay(displayClass: AnyClass, descriptor: AnyObject) -> AnyObject? {
        guard let raw = allocRaw(displayClass) else { return nil }
        let sel = NSSelectorFromString("initWithDescriptor:")
        guard let imp = class_getMethodImplementation(displayClass, sel) else {
            raw.release()
            return nil
        }
        let fn = unsafeBitCast(imp, to: InitWithObjectIMP.self)
        return fn(raw, sel, descriptor)?.takeRetainedValue()
    }

    private static func applySettings(display: AnyObject, settings: AnyObject) -> Bool {
        let sel = NSSelectorFromString("applySettings:")
        guard let cls: AnyClass = object_getClass(display),
              class_respondsToSelector(cls, sel),
              let imp = class_getMethodImplementation(cls, sel) else {
            return false
        }
        let fn = unsafeBitCast(imp, to: ApplySettingsIMP.self)
        return fn(display, sel, settings)
    }

    private static func getDisplayID(display: AnyObject) -> CGDirectDisplayID {
        let sel = NSSelectorFromString("displayID")
        guard let cls: AnyClass = object_getClass(display),
              class_respondsToSelector(cls, sel),
              let imp = class_getMethodImplementation(cls, sel) else {
            return 0
        }
        let fn = unsafeBitCast(imp, to: GetUInt32IMP.self)
        return fn(display, sel)
    }

    @discardableResult
    private static func setUInt32(_ target: AnyObject, selector: String, value: UInt32) -> Bool {
        let sel = NSSelectorFromString(selector)
        guard let cls: AnyClass = object_getClass(target),
              class_respondsToSelector(cls, sel),
              let imp = class_getMethodImplementation(cls, sel) else {
            return false
        }
        let fn = unsafeBitCast(imp, to: SetUInt32IMP.self)
        fn(target, sel, value)
        return true
    }

    @discardableResult
    private static func setObject(_ target: AnyObject, selector: String, value: AnyObject) -> Bool {
        let sel = NSSelectorFromString(selector)
        guard let cls: AnyClass = object_getClass(target),
              class_respondsToSelector(cls, sel),
              let imp = class_getMethodImplementation(cls, sel) else {
            return false
        }
        let fn = unsafeBitCast(imp, to: SetObjectIMP.self)
        fn(target, sel, value)
        return true
    }

    @discardableResult
    private static func setBlock(_ target: AnyObject, selector: String, block: AnyObject) -> Bool {
        setObject(target, selector: selector, value: block)
    }

    @discardableResult
    private static func setCGSize(_ target: AnyObject, selector: String, value: CGSize) -> Bool {
        let sel = NSSelectorFromString(selector)
        guard let cls: AnyClass = object_getClass(target),
              class_respondsToSelector(cls, sel),
              let imp = class_getMethodImplementation(cls, sel) else {
            return false
        }
        let fn = unsafeBitCast(imp, to: SetCGSizeIMP.self)
        fn(target, sel, value)
        return true
    }

    @discardableResult
    private static func setCGPoint(_ target: AnyObject, selector: String, value: CGPoint) -> Bool {
        let sel = NSSelectorFromString(selector)
        guard let cls: AnyClass = object_getClass(target),
              class_respondsToSelector(cls, sel),
              let imp = class_getMethodImplementation(cls, sel) else {
            return false
        }
        let fn = unsafeBitCast(imp, to: SetCGPointIMP.self)
        fn(target, sel, value)
        return true
    }
}

/// Manages per-actor off-screen virtual display lifetimes with capacity bounds and guaranteed cleanup.
@MainActor
public final class ActorVirtualDisplayPool {
    public let maxDisplays: Int
    public let backend: any VirtualDisplayBackend
    private var handles: [String: VirtualDisplayHandle] = [:]

    public init(
        backend: any VirtualDisplayBackend = CoreGraphicsVirtualDisplayBackend.shared,
        maxDisplays: Int = 6
    ) {
        self.backend = backend
        self.maxDisplays = max(1, maxDisplays)
    }

    public var isAvailable: Bool { backend.isAvailable }

    public var activeCount: Int { handles.count }

    public func handle(for actorID: String) -> VirtualDisplayHandle? {
        guard let existing = handles[actorID], existing.isActive else {
            handles.removeValue(forKey: actorID)
            return nil
        }
        return existing
    }

    public func displayID(for actorID: String) -> CGDirectDisplayID? {
        handle(for: actorID)?.displayID
    }

    /// Allocates (or returns the existing) isolated virtual display for `actor`.
    public func attach(
        for actor: ActorSeen,
        spec: VirtualDisplaySpec? = nil,
        onTerminated: (@Sendable () -> Void)? = nil
    ) -> VirtualDisplayHandle? {
        if let existing = handle(for: actor.id) {
            return existing
        }
        guard backend.isAvailable else { return nil }
        guard handles.count < maxDisplays else { return nil }
        let resolvedSpec = spec ?? VirtualDisplaySpec.forActor(actor)
        let actorID = actor.id
        guard let created = backend.createDisplay(actorID: actorID, spec: resolvedSpec, onTerminated: { [weak self] in
            Task { @MainActor [weak self] in
                self?.handles.removeValue(forKey: actorID)
            }
            onTerminated?()
        }) else {
            return nil
        }
        handles[actorID] = created
        return created
    }

    /// Tears down and releases the actor's virtual display if attached.
    public func detach(actorID: String) {
        guard let existing = handles.removeValue(forKey: actorID) else { return }
        backend.destroyDisplay(existing)
    }

    /// Releases every allocated virtual display cleanly (called on app quit).
    public func detachAll() {
        let all = Array(handles.values)
        handles.removeAll()
        for handle in all {
            backend.destroyDisplay(handle)
        }
    }
}

// MARK: - Open-DATA Surface Attachment, Live Frame, and Honest Feed State

/// Explicit binding between an actor and an isolated surface provider.
/// Uses open string `providerID` values from `tools/capture-the-screen/read-data/surface-providers.json`.
public struct ActorSurfaceAttachment: Codable, Equatable, Sendable {
    public let actorID: String
    public let providerID: String
    public let displayID: CGDirectDisplayID?
    public let windowID: CGWindowID?
    public let label: String
    public let isolatesUserDesktop: Bool
    public let attachedAt: Date

    public init(
        actorID: String,
        providerID: String,
        displayID: CGDirectDisplayID? = nil,
        windowID: CGWindowID? = nil,
        label: String,
        isolatesUserDesktop: Bool,
        attachedAt: Date = Date()
    ) {
        self.actorID = actorID
        self.providerID = providerID
        self.displayID = displayID
        self.windowID = windowID
        self.label = label
        self.isolatesUserDesktop = isolatesUserDesktop
        self.attachedAt = attachedAt
    }
}

/// One real frame pushed by an active isolated actor surface stream (never synthetic/mocked in production).
public struct ActorSurfaceFrame: @unchecked Sendable {
    public let actorID: String
    public let providerID: String
    public let image: CGImage
    public let appName: String
    public let windowTitle: String?
    public let windowID: CGWindowID
    public let displayID: CGDirectDisplayID?
    public let width: Int
    public let height: Int
    public let capturedAt: Date
    public let isIsolatedSurface: Bool

    public init(
        actorID: String,
        providerID: String,
        image: CGImage,
        appName: String,
        windowTitle: String? = nil,
        windowID: CGWindowID = 0,
        displayID: CGDirectDisplayID? = nil,
        capturedAt: Date = Date(),
        isIsolatedSurface: Bool = true
    ) {
        self.actorID = actorID
        self.providerID = providerID
        self.image = image
        self.appName = appName
        self.windowTitle = windowTitle
        self.windowID = windowID
        self.displayID = displayID
        self.width = image.width
        self.height = image.height
        self.capturedAt = capturedAt
        self.isIsolatedSurface = isIsolatedSurface
    }

    public func asGlanceSnapshot() -> ActorGlanceSnapshot {
        ActorGlanceSnapshot(
            image: image,
            appName: appName,
            windowTitle: windowTitle,
            windowID: windowID,
            providerID: providerID,
            displayID: displayID
        )
    }
}

/// Honest, transparent per-actor live surface state rendered in `SurfaceViewerWindow` and hover glances.
public struct ActorSurfaceFeedState: Equatable, Sendable {
    public enum Status: Equatable, Sendable {
        case dormant
        case waitingForFirstFrame
        case streaming(fps: Double, width: Int, height: Int)
        case noAttachedSurface(reason: String)
    }

    public let actorID: String
    public let providerID: String
    public let tierID: String
    public let status: Status
    public let attachmentLabel: String?
    public let isIsolatedDesktop: Bool
    public let lastFrameAt: Date?
    public let frameCount: Int

    public init(
        actorID: String,
        providerID: String,
        tierID: String,
        status: Status,
        attachmentLabel: String? = nil,
        isIsolatedDesktop: Bool = false,
        lastFrameAt: Date? = nil,
        frameCount: Int = 0
    ) {
        self.actorID = actorID
        self.providerID = providerID
        self.tierID = tierID
        self.status = status
        self.attachmentLabel = attachmentLabel
        self.isIsolatedDesktop = isIsolatedDesktop
        self.lastFrameAt = lastFrameAt
        self.frameCount = frameCount
    }

    public var isLiveStreaming: Bool {
        if case .streaming = status { return true }
        return false
    }

    public var badgeText: String {
        switch status {
        case .dormant:
            return "Idle"
        case .waitingForFirstFrame:
            return providerID == "virtual_display" ? "Virtual Display…" : "Connecting…"
        case .streaming:
            return providerID == "virtual_display" ? "Isolated Display" : "Live Window"
        case .noAttachedSurface:
            return "Activity view"
        }
    }

    public var badgeIcon: String {
        switch status {
        case .dormant:
            return "moon.zzz"
        case .waitingForFirstFrame, .streaming:
            return providerID == "virtual_display" ? "display" : "macwindow"
        case .noAttachedSurface:
            return "terminal"
        }
    }

    public var fallbackReason: String? {
        if case .noAttachedSurface(let reason) = status { return reason }
        return nil
    }
}

// MARK: - Live Isolated Surface Stream Backend (`ScreenCaptureKit` — Zero Focus Stealing)

/// Handle to one running live surface stream; `stop()` immediately halts capture (0 Hz).
public final class ActorSurfaceStreamToken: @unchecked Sendable {
    private let lock = NSLock()
    private var _stopped = false
    private let stopHandler: @Sendable () -> Void

    public var isStopped: Bool {
        lock.lock()
        defer { lock.unlock() }
        return _stopped
    }

    public init(stopHandler: @escaping @Sendable () -> Void) {
        self.stopHandler = stopHandler
    }

    public func stop() {
        lock.lock()
        let shouldRun = !_stopped
        _stopped = true
        lock.unlock()
        if shouldRun {
            stopHandler()
        }
    }
}

/// Abstract capture backend enabling hermetic unit testing of `ActorSurfaceStreamHub`.
public protocol ActorSurfaceCaptureBackend: Sendable {
    /// Whether a password can be kept out of its pictures now. Without that nothing goes to friends.
    var hidesPasswords: Bool { get }
    var hasScreenRecordingAccess: Bool { get }
    func listWindowCandidates() async -> [ActorSurfaceWindowCandidate]
    func startWindowStream(
        actorID: String,
        candidate: ActorSurfaceWindowCandidate,
        maxEdgePx: Int,
        maxFPS: Int,
        onFrame: @escaping @Sendable (ActorSurfaceFrame) -> Void,
        onEnded: @escaping @Sendable (String) -> Void
    ) async -> ActorSurfaceStreamToken?
    func startDisplayStream(
        actorID: String,
        displayID: CGDirectDisplayID,
        label: String,
        maxEdgePx: Int,
        maxFPS: Int,
        onFrame: @escaping @Sendable (ActorSurfaceFrame) -> Void,
        onEnded: @escaping @Sendable (String) -> Void
    ) async -> ActorSurfaceStreamToken?
}

extension ActorSurfaceCaptureBackend {
    public var hidesPasswords: Bool { true }
}

/// Dedicated `SCStream` output + delegate that converts only `.complete` dirty frames
/// off-main-thread and never activates, raises, or focuses any target window.
private final class IsolatedSCStreamAdapter: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    private let actorID: String
    private let providerID: String
    private let appName: String
    private let windowTitle: String?
    private let windowID: CGWindowID
    private let displayID: CGDirectDisplayID?
    private let isIsolatedSurface: Bool
    private let ciContext = CIContext(options: [.cacheIntermediates: false])
    private let onFrame: @Sendable (ActorSurfaceFrame) -> Void
    private let onEnded: @Sendable (String) -> Void

    private let lock = NSLock()
    private var stopped = false
    private var stream: SCStream?
    /// Set before the stream starts: friends get only what this lets through.
    var safe: SafePictures?

    init(
        actorID: String,
        providerID: String,
        appName: String,
        windowTitle: String?,
        windowID: CGWindowID,
        displayID: CGDirectDisplayID?,
        isIsolatedSurface: Bool,
        onFrame: @escaping @Sendable (ActorSurfaceFrame) -> Void,
        onEnded: @escaping @Sendable (String) -> Void
    ) {
        self.actorID = actorID
        self.providerID = providerID
        self.appName = appName
        self.windowTitle = windowTitle
        self.windowID = windowID
        self.displayID = displayID
        self.isIsolatedSurface = isIsolatedSurface
        self.onFrame = onFrame
        self.onEnded = onEnded
    }

    func attach(stream: SCStream) {
        lock.lock()
        self.stream = stream
        lock.unlock()
    }

    func stop() {
        lock.lock()
        if stopped {
            lock.unlock()
            return
        }
        stopped = true
        let s = stream
        stream = nil
        lock.unlock()
        safe?.close()

        if let s {
            Task.detached(priority: .utility) {
                try? await s.stopCapture()
            }
        }
    }

    /// A picture of how it looks now, for friends. By itself none comes while nothing changes.
    func getNewer(_ filter: SCContentFilter, _ config: SCStreamConfiguration) async {
        let asked = DispatchTime.now().uptimeNanoseconds
        if let picture = try? await SCScreenshotManager.captureSampleBuffer(contentFilter: filter, configuration: config) { safe?.take(picture, asked: asked) }
    }

    /// Nothing more goes out, and whoever shares hears why.
    func end(_ why: String) {
        let isOver = lock.withLock { stopped }
        stop()
        if !isOver { onEnded(why) }
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen else { return }
        lock.lock()
        let isStopped = stopped
        lock.unlock()
        guard !isStopped else { return }

        // Only process complete dirty frames — never emit blank/idle/suspended frames.
        if let attachmentsArray = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
           let attachments = attachmentsArray.first,
           let statusRaw = attachments[.status] as? Int,
           let status = SCFrameStatus(rawValue: statusRaw),
           status != .complete {
            return
        }

        if let safe { return safe.add(sampleBuffer) }
        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        show(pixelBuffer)
    }

    func show(_ pixelBuffer: CVPixelBuffer) {
        lock.lock()
        let isStopped = stopped
        lock.unlock()
        guard !isStopped else { return }
        let ciImage = CIImage(cvPixelBuffer: pixelBuffer)
        let extent = ciImage.extent
        guard extent.width >= 2, extent.height >= 2,
              let cgImage = ciContext.createCGImage(ciImage, from: extent) else {
            return
        }

        let frame = ActorSurfaceFrame(
            actorID: actorID,
            providerID: providerID,
            image: cgImage,
            appName: appName,
            windowTitle: windowTitle,
            windowID: windowID,
            displayID: displayID,
            capturedAt: Date(),
            isIsolatedSurface: isIsolatedSurface
        )
        onFrame(frame)
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        lock.lock()
        let wasStopped = stopped
        stopped = true
        self.stream = nil
        lock.unlock()
        guard !wasStopped else { return }
        let reason = providerID == "virtual_display"
            ? "Virtual display disconnected"
            : "Attached window closed or unavailable"
        onEnded(ScreenCaptureKitSurfaceBackend.isEndedByItself(error) ? reason : ScreenCaptureKitSurfaceBackend.stoppedInMacOS)
    }
}

/// The filter a screen is shared with: everything but xDive itself and the apps that keep the person's passwords. When one of those
/// opens its first window during the share, no picture goes out until the filter leaves it out too.
private final class FriendsFilter: @unchecked Sendable {
    private let displayID: CGDirectDisplayID, config: SCStreamConfiguration
    private let lock = NSLock()
    private var filter: SCContentFilter, without: Set<pid_t>
    /// Pictures from before that were made with an older one. On the computer's own clock, in nanoseconds.
    private var since: UInt64 = 0
    private var isChanging = false
    /// Only on the queue of the pictures.
    private lazy var watch = ManagerWatch(isLeftOut: { [unowned self] in leavesOut($0) })
    weak var stream: SCStream?
    weak var adapter: IsolatedSCStreamAdapter?

    init(_ display: SCDisplay, _ content: SCShareableContent, _ config: SCStreamConfiguration) {
        (displayID, self.config, (filter, without)) = (display.displayID, config, Self.make(display, content))
    }

    private static func make(_ display: SCDisplay, _ content: SCShareableContent) -> (SCContentFilter, Set<pid_t>) {
        let without = PasswordManagers.among(content.applications.map(\.processID)).union([getpid()])
        return (SCContentFilter(display: display, excludingApplications: content.applications.filter { without.contains($0.processID) }, exceptingWindows: []), without)
    }

    var now: SCContentFilter { lock.withLock { filter } }
    func leavesOut(_ app: pid_t) -> Bool { app == getpid() || lock.withLock { without.contains(app) } }

    /// On the queue of the pictures: whether one that the screen showed then may have a password manager in it.
    func mayShowOne(_ shown: UInt64) -> Bool {
        guard watch.mayShowOne() else { return lock.withLock { shown < since } }
        follow()
        return true
    }

    private func follow() {
        guard lock.withLock({ defer { isChanging = true }; return !isChanging }) else { return }
        Task {
            defer { lock.withLock { isChanging = false } }
            guard let stream, let content = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false),
                  let display = content.displays.first(where: { $0.displayID == displayID }) else { adapter?.end("The screen could not be checked again."); return }
            let new = Self.make(display, content)
            do { try await stream.updateContentFilter(new.0) } catch { adapter?.end("The screen's filter could not be changed."); return }
            // One that was made with the old one may still be on its way, and a little newer than now.
            let soon = 0.1
            lock.withLock { (filter, without, since) = (new.0, new.1, DispatchTime.now().uptimeNanoseconds + UInt64(soon * 1e9)) }
            try? await Task.sleep(for: .seconds(soon * 1.5))
            await getNewer()
        }
    }

    func getNewer() async { await adapter?.getNewer(now, config) }
}

/// Real macOS ScreenCaptureKit backend for isolated `virtual_display` and `desktop_independent_window` streams.
/// Strictly zero focus stealing: never activates apps, never raises windows, never prompts OS permission dialogs.
public final class ScreenCaptureKitSurfaceBackend: ActorSurfaceCaptureBackend, @unchecked Sendable {
    public static let shared = ScreenCaptureKitSurfaceBackend()
    /// Its pictures leave this Mac, so a password is black in every one of them.
    public static let forFriends = ScreenCaptureKitSurfaceBackend(isForFriends: true)

    /// Why a recording ended: the person stopped it with macOS's own button. It never begins again by itself then.
    public static let stoppedInMacOS = "You stopped it in macOS"

    let isForFriends: Bool

    public init(isForFriends: Bool = false) { self.isForFriends = isForFriends }

    /// Whether macOS says for sure that nobody stopped a recording: its own service fell over, there is nothing left to record, or the
    /// system ended it, as when the screen sleeps. Everything else counts as the person's own stop.
    static func isEndedByItself(_ error: Error) -> Bool {
        let error = error as NSError
        // -3804 and -3805: no line to macOS's recorder any more. -3811: it failed inside. -3813 to -3815: no window, no display, nothing to
        // record. -3821: "stopped by the system". The person's own stop is -3817, and -3801 says that they don't allow it.
        return error.domain == SCStreamErrorDomain && [-3804, -3805, -3811, -3813, -3814, -3815, -3821].contains(error.code)
    }

    public var hidesPasswords: Bool { !isForFriends || AXIsProcessTrusted() }

    public var hasScreenRecordingAccess: Bool {
        CGPreflightScreenCaptureAccess()
    }

    public func listWindowCandidates() async -> [ActorSurfaceWindowCandidate] {
        guard hasScreenRecordingAccess else { return [] }
        do {
            // `onScreenWindowsOnly: false` discovers occluded/background windows cleanly without raising them.
            let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: false)
            return content.windows.compactMap { win in
                guard let app = win.owningApplication else { return nil }
                return ActorSurfaceWindowCandidate(
                    windowID: win.windowID,
                    appName: app.applicationName,
                    bundleIdentifier: app.bundleIdentifier,
                    title: win.title ?? "",
                    bounds: win.frame,
                    isOnScreen: win.isOnScreen
                )
            }
        } catch {
            return []
        }
    }

    public func startWindowStream(
        actorID: String,
        candidate: ActorSurfaceWindowCandidate,
        maxEdgePx: Int,
        maxFPS: Int,
        onFrame: @escaping @Sendable (ActorSurfaceFrame) -> Void,
        onEnded: @escaping @Sendable (String) -> Void
    ) async -> ActorSurfaceStreamToken? {
        guard hasScreenRecordingAccess else { return nil }
        guard !Task.isCancelled else { return nil }

        do {
            let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: false)
            guard !Task.isCancelled,
                  let scWindow = content.windows.first(where: { $0.windowID == candidate.windowID }) else {
                return nil
            }

            let filter = SCContentFilter(desktopIndependentWindow: scWindow)
            let config = Self.streamConfiguration(
                sourceWidth: scWindow.frame.width,
                sourceHeight: scWindow.frame.height,
                maxEdgePx: maxEdgePx,
                maxFPS: maxFPS,
                showsCursor: false
            )

            let trimmedTitle = candidate.title.trimmingCharacters(in: .whitespacesAndNewlines)
            let adapter = IsolatedSCStreamAdapter(
                actorID: actorID,
                providerID: "desktop_independent_window",
                appName: candidate.appName,
                windowTitle: trimmedTitle.isEmpty ? nil : trimmedTitle,
                windowID: candidate.windowID,
                displayID: nil,
                isIsolatedSurface: true,
                onFrame: onFrame,
                onEnded: onEnded
            )

            let queue = DispatchQueue(label: "ai.xdive.surface.window.\(candidate.windowID)", qos: .userInitiated)
            let stream = SCStream(filter: filter, configuration: config, delegate: adapter)
            if isForFriends {
                let safe = SafePictures(.window(candidate.windowID, of: scWindow.owningApplication?.processID ?? 0), queue: queue) { [weak adapter] in adapter?.show($0) }
                safe.gate.getNewer = { [weak adapter] in Task { await adapter?.getNewer(filter, config) } }
                adapter.safe = safe
            }
            try stream.addStreamOutput(adapter, type: .screen, sampleHandlerQueue: queue)
            adapter.attach(stream: stream)

            // Seed one immediate real frame via desktopIndependentWindow screenshot so static windows
            // appear right away even before the window next repaints (still zero focus stealing).
            if isForFriends { await adapter.getNewer(filter, config) } else if let initial = try? await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config),
               !Task.isCancelled {
                onFrame(ActorSurfaceFrame(
                    actorID: actorID,
                    providerID: "desktop_independent_window",
                    image: initial,
                    appName: candidate.appName,
                    windowTitle: trimmedTitle.isEmpty ? nil : trimmedTitle,
                    windowID: candidate.windowID,
                    displayID: nil,
                    capturedAt: Date(),
                    isIsolatedSurface: true
                ))
            }

            guard !Task.isCancelled else {
                adapter.stop()
                return nil
            }

            try await stream.startCapture()
            return ActorSurfaceStreamToken {
                adapter.stop()
            }
        } catch {
            return nil
        }
    }

    public func startDisplayStream(
        actorID: String,
        displayID: CGDirectDisplayID,
        label: String,
        maxEdgePx: Int,
        maxFPS: Int,
        onFrame: @escaping @Sendable (ActorSurfaceFrame) -> Void,
        onEnded: @escaping @Sendable (String) -> Void
    ) async -> ActorSurfaceStreamToken? {
        guard hasScreenRecordingAccess else { return nil }
        guard !Task.isCancelled else { return nil }

        // A freshly created CGVirtualDisplay can take ~50-150ms to surface in SCShareableContent.
        var matchedDisplay: SCDisplay?
        var latestContent: SCShareableContent?
        for attempt in 0..<6 {
            guard !Task.isCancelled else { return nil }
            if let content = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false) {
                latestContent = content
                if let found = content.displays.first(where: { $0.displayID == displayID }) {
                    matchedDisplay = found
                    break
                }
            }
            if attempt < 5 {
                try? await Task.sleep(for: .milliseconds(80))
            }
        }

        guard let scDisplay = matchedDisplay, let content = latestContent, !Task.isCancelled else {
            return nil
        }

        let me = ProcessInfo.processInfo.processIdentifier
        let config = Self.streamConfiguration(
            sourceWidth: CGFloat(scDisplay.width),
            sourceHeight: CGFloat(scDisplay.height),
            maxEdgePx: maxEdgePx,
            maxFPS: maxFPS,
            showsCursor: true
        )
        let friends = isForFriends ? FriendsFilter(scDisplay, content, config) : nil
        let filter = friends?.now ?? SCContentFilter(display: scDisplay, excludingWindows: content.windows.filter { $0.owningApplication?.processID == me })

        let adapter = IsolatedSCStreamAdapter(
            actorID: actorID,
            providerID: "virtual_display",
            appName: "Virtual Display",
            windowTitle: label,
            windowID: 0,
            displayID: displayID,
            isIsolatedSurface: true,
            onFrame: onFrame,
            onEnded: onEnded
        )

        do {
            let queue = DispatchQueue(label: "ai.xdive.surface.display.\(displayID)", qos: .userInitiated)
            let stream = SCStream(filter: filter, configuration: config, delegate: adapter)
            if let friends {
                let safe = SafePictures(.display(displayID), queue: queue, isLeftOut: { friends.leavesOut($0.pid) }, isFromBefore: { friends.mayShowOne($0) }) { [weak adapter] in adapter?.show($0) }
                safe.gate.getNewer = { Task { await friends.getNewer() } }
                (friends.stream, friends.adapter, adapter.safe) = (stream, adapter, safe)
            }
            try stream.addStreamOutput(adapter, type: .screen, sampleHandlerQueue: queue)
            adapter.attach(stream: stream)

            if isForFriends { await adapter.getNewer(filter, config) } else if let initial = try? await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config),
               !Task.isCancelled {
                onFrame(ActorSurfaceFrame(
                    actorID: actorID,
                    providerID: "virtual_display",
                    image: initial,
                    appName: "Virtual Display",
                    windowTitle: label,
                    windowID: 0,
                    displayID: displayID,
                    capturedAt: Date(),
                    isIsolatedSurface: true
                ))
            }

            guard !Task.isCancelled else {
                adapter.stop()
                return nil
            }

            try await stream.startCapture()
            return ActorSurfaceStreamToken {
                adapter.stop()
            }
        } catch {
            adapter.stop()
            return nil
        }
    }

    private static func streamConfiguration(
        sourceWidth: CGFloat,
        sourceHeight: CGFloat,
        maxEdgePx: Int,
        maxFPS: Int,
        showsCursor: Bool
    ) -> SCStreamConfiguration {
        let cfg = SCStreamConfiguration()
        let srcW = max(1.0, sourceWidth)
        let srcH = max(1.0, sourceHeight)
        let cap = CGFloat(max(120, maxEdgePx))
        let scale = min(1.0, cap / max(srcW, srcH))
        cfg.width = max(2, Int((srcW * scale).rounded()))
        cfg.height = max(2, Int((srcH * scale).rounded()))
        cfg.pixelFormat = kCVPixelFormatType_32BGRA
        cfg.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(max(1, min(60, maxFPS))))
        cfg.scalesToFit = true
        cfg.showsCursor = showsCursor
        cfg.queueDepth = 3
        return cfg
    }
}

// MARK: - Unified Demand-Tiered Actor Surface Stream Hub (Phase S2)

/// Single demand-tiered live surface coordinator powering both `SurfaceViewerWindow` (`1 / K / All`)
/// and `ActorHoverGlanceController` with strict `0 Hz` dormant idle, real `SCStream` isolated capture,
/// per-actor `CGVirtualDisplay` allocation, and honest `activity_canvas` fallback (zero fake frames).
@MainActor
public final class ActorSurfaceStreamHub: ObservableObject {
    public static let shared = ActorSurfaceStreamHub()

    private struct ActiveStreamKey: Equatable {
        let providerID: String
        let displayID: CGDirectDisplayID?
        let windowID: CGWindowID?
        let maxEdgePx: Int
        let maxFPS: Int
    }

    private struct ActiveStreamEntry {
        let key: ActiveStreamKey
        let token: ActorSurfaceStreamToken
    }

    @Published public private(set) var frames: [String: ActorSurfaceFrame] = [:]
    @Published public private(set) var feedStates: [String: ActorSurfaceFeedState] = [:]
    @Published public private(set) var attachments: [String: ActorSurfaceAttachment] = [:]
    @Published public private(set) var availableWindows: [ActorSurfaceWindowCandidate] = []
    @Published public private(set) var screenRecordingGranted: Bool

    public let registry: ActorSurfaceProviderRegistry
    public let virtualDisplays: ActorVirtualDisplayPool
    private let captureBackend: any ActorSurfaceCaptureBackend

    private var activeStreams: [String: ActiveStreamEntry] = [:]
    private var frameTimestamps: [String: [Date]] = [:]
    private var reconcileTask: Task<Void, Never>?
    private var currentTargets: [ActorSeen] = []
    private var currentTierID: String = "dormant"
    private var currentMaxEdgePx: Int = 0
    private var currentTargetFPS: Int = 0

    public var virtualDisplayAvailable: Bool { virtualDisplays.isAvailable }
    public var activeStreamCount: Int { activeStreams.count }

    public init(
        registry: ActorSurfaceProviderRegistry = .shared,
        virtualDisplays: ActorVirtualDisplayPool? = nil,
        captureBackend: any ActorSurfaceCaptureBackend = ScreenCaptureKitSurfaceBackend.shared
    ) {
        self.registry = registry
        self.virtualDisplays = virtualDisplays ?? ActorVirtualDisplayPool()
        self.captureBackend = captureBackend
        self.screenRecordingGranted = captureBackend.hasScreenRecordingAccess
    }

    // MARK: - Demand-Tiered Streaming Control

    /// Updates which actors are actively viewed and at what demand tier.
    /// Passing `tierID == "dormant"` or empty `actors` immediately stops all capture streams (`0 Hz`).
    public func setActiveTargets(
        _ actors: [ActorSeen],
        tierID: String = "live",
        maxEdgePx: Int = 720,
        targetFPS: Int = 15
    ) {
        let tier = registry.demandTier(id: tierID)
        let tierEnabled = tier?.captureEnabled ?? (tierID != "dormant")
        let tierMaxFPS = tier.map { $0.maxFPS > 0 ? min(targetFPS, $0.maxFPS) : 0 } ?? targetFPS
        let tierMaxEdge = tier.map { $0.maxEdgePx > 0 ? min(maxEdgePx, $0.maxEdgePx) : maxEdgePx } ?? maxEdgePx

        currentTargets = actors
        currentTierID = tierID
        currentMaxEdgePx = max(120, tierMaxEdge)
        currentTargetFPS = max(0, tierMaxFPS)

        guard tierEnabled, !actors.isEmpty, currentTargetFPS > 0 else {
            stopAllStreams(markDormant: true)
            return
        }

        let targetIDs = Set(actors.map(\.id))
        // Immediately stop streams for actors no longer visible.
        for actorID in Array(activeStreams.keys) where !targetIDs.contains(actorID) {
            stopStream(for: actorID)
            feedStates.removeValue(forKey: actorID)
            frames.removeValue(forKey: actorID)
        }

        reconcileTask?.cancel()
        let snapshotActors = actors
        let edge = currentMaxEdgePx
        let fps = currentTargetFPS
        let resolvedTier = tierID
        reconcileTask = Task { @MainActor [weak self] in
            await self?.reconcile(actors: snapshotActors, tierID: resolvedTier, maxEdgePx: edge, targetFPS: fps)
        }
    }

    /// Stops every active capture stream immediately (`0 Hz` dormant). Keeps explicit virtual display attachments alive.
    public func stopAll() {
        currentTargets = []
        currentTierID = "dormant"
        currentTargetFPS = 0
        stopAllStreams(markDormant: true)
    }

    /// Stops every stream AND destroys every allocated virtual display (called on app quit).
    public func shutdown() {
        stopAll()
        attachments.removeAll()
        virtualDisplays.detachAll()
    }

    // MARK: - Per-Actor Isolated Surface Attachments (Virtual Display / Pinned Background Window)

    /// Allocates an isolated off-screen `CGVirtualDisplay` for `actor` (zero focus stealing)
    /// and promotes that actor's live feed to `"virtual_display"`.
    @discardableResult
    public func attachVirtualDisplay(for actor: ActorSeen, spec: VirtualDisplaySpec? = nil) -> ActorSurfaceAttachment? {
        let actorID = actor.id
        guard let handle = virtualDisplays.attach(for: actor, spec: spec, onTerminated: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if self.attachments[actorID]?.providerID == "virtual_display" {
                    self.attachments.removeValue(forKey: actorID)
                    self.stopStream(for: actorID)
                    self.frames.removeValue(forKey: actorID)
                    self.feedStates[actorID] = ActorSurfaceFeedState(
                        actorID: actorID,
                        providerID: self.registry.fallbackProviderID,
                        tierID: self.currentTierID,
                        status: .noAttachedSurface(reason: "Virtual display closed"),
                        isIsolatedDesktop: false
                    )
                }
            }
        }) else {
            return nil
        }

        let attachment = ActorSurfaceAttachment(
            actorID: actorID,
            providerID: "virtual_display",
            displayID: handle.displayID,
            windowID: nil,
            label: handle.spec.name,
            isolatesUserDesktop: true
        )
        attachments[actorID] = attachment
        reconcileCurrentTargetsIfActive()
        return attachment
    }

    /// Pins a specific background window (`SCContentFilter.desktopIndependentWindow`) to `actor`
    /// without activating or raising it.
    @discardableResult
    public func attachWindow(_ candidate: ActorSurfaceWindowCandidate, for actor: ActorSeen) -> ActorSurfaceAttachment {
        // Release any previously owned virtual display for this actor cleanly.
        if attachments[actor.id]?.providerID == "virtual_display" {
            virtualDisplays.detach(actorID: actor.id)
        }
        let trimmedTitle = candidate.title.trimmingCharacters(in: .whitespacesAndNewlines)
        let label = trimmedTitle.isEmpty ? candidate.appName : "\(candidate.appName) · \(trimmedTitle)"
        let attachment = ActorSurfaceAttachment(
            actorID: actor.id,
            providerID: "desktop_independent_window",
            displayID: nil,
            windowID: candidate.windowID,
            label: label,
            isolatesUserDesktop: false
        )
        attachments[actor.id] = attachment
        reconcileCurrentTargetsIfActive()
        return attachment
    }

    /// Detaches any explicit virtual display or pinned window from `actorID` and tears down owned virtual displays.
    public func detachSurface(for actorID: String) {
        let hadVirtual = attachments[actorID]?.providerID == "virtual_display"
        attachments.removeValue(forKey: actorID)
        if hadVirtual {
            virtualDisplays.detach(actorID: actorID)
        }
        stopStream(for: actorID)
        frames.removeValue(forKey: actorID)
        reconcileCurrentTargetsIfActive()
    }

    /// Refreshes the list of selectable open windows (excluding xdive's own chrome) without stealing focus.
    public func refreshAvailableWindows() async {
        screenRecordingGranted = captureBackend.hasScreenRecordingAccess
        guard screenRecordingGranted else {
            availableWindows = []
            return
        }
        let all = await captureBackend.listWindowCandidates()
        availableWindows = ActorSurfaceWindowMatcher.eligibleCandidates(from: all)
    }

    /// Returns a fresh snapshot if the actor already has an active stream frame (zero capture overhead for hover glance).
    public func latestSnapshot(for actorID: String, maxAgeSeconds: TimeInterval = 2.0) -> ActorGlanceSnapshot? {
        guard let frame = frames[actorID],
              Date().timeIntervalSince(frame.capturedAt) <= maxAgeSeconds else {
            return nil
        }
        return frame.asGlanceSnapshot()
    }

    public func hasVirtualDisplay(for actorID: String) -> Bool {
        attachments[actorID]?.providerID == "virtual_display" && virtualDisplays.displayID(for: actorID) != nil
    }

    // MARK: - Internal Reconciliation

    private func reconcileCurrentTargetsIfActive() {
        guard currentTierID != "dormant", !currentTargets.isEmpty, currentTargetFPS > 0 else { return }
        setActiveTargets(
            currentTargets,
            tierID: currentTierID,
            maxEdgePx: currentMaxEdgePx,
            targetFPS: currentTargetFPS
        )
    }

    private func stopAllStreams(markDormant: Bool) {
        reconcileTask?.cancel()
        reconcileTask = nil
        let ids = Array(activeStreams.keys)
        for id in ids {
            stopStream(for: id)
        }
        if markDormant {
            for actorID in Array(feedStates.keys) {
                if let existing = feedStates[actorID] {
                    feedStates[actorID] = ActorSurfaceFeedState(
                        actorID: actorID,
                        providerID: existing.providerID,
                        tierID: "dormant",
                        status: .dormant,
                        attachmentLabel: existing.attachmentLabel,
                        isIsolatedDesktop: existing.isIsolatedDesktop,
                        lastFrameAt: existing.lastFrameAt,
                        frameCount: existing.frameCount
                    )
                }
            }
        }
    }

    private func stopStream(for actorID: String) {
        if let entry = activeStreams.removeValue(forKey: actorID) {
            entry.token.stop()
        }
        frameTimestamps.removeValue(forKey: actorID)
    }

    private func reconcile(actors: [ActorSeen], tierID: String, maxEdgePx: Int, targetFPS: Int) async {
        screenRecordingGranted = captureBackend.hasScreenRecordingAccess
        guard !Task.isCancelled else { return }

        guard screenRecordingGranted else {
            for actor in actors {
                stopStream(for: actor.id)
                frames.removeValue(forKey: actor.id)
                feedStates[actor.id] = ActorSurfaceFeedState(
                    actorID: actor.id,
                    providerID: registry.fallbackProviderID,
                    tierID: tierID,
                    status: .noAttachedSurface(reason: "Screen Recording permission needed for live frames"),
                    attachmentLabel: attachments[actor.id]?.label,
                    isIsolatedDesktop: false
                )
            }
            return
        }

        // Fetch window candidates once for the entire batch (excluding xdive's own windows).
        let rawCandidates = await captureBackend.listWindowCandidates()
        guard !Task.isCancelled else { return }
        let eligible = ActorSurfaceWindowMatcher.eligibleCandidates(from: rawCandidates)
        availableWindows = eligible

        // Separate actors with virtual displays from actors that need window resolution.
        var pinnedWindows: [String: CGWindowID] = [:]
        var windowResolutionActors: [ActorSeen] = []
        for actor in actors {
            if let att = attachments[actor.id], att.providerID == "virtual_display", att.displayID != nil {
                continue
            }
            if let att = attachments[actor.id], att.providerID == "desktop_independent_window", let wid = att.windowID {
                pinnedWindows[actor.id] = wid
            }
            windowResolutionActors.append(actor)
        }

        let matchedWindows = ActorSurfaceWindowMatcher.matchBatch(
            for: windowResolutionActors,
            in: eligible,
            pinnedWindowIDs: pinnedWindows
        )

        for actor in actors {
            guard !Task.isCancelled else { return }

            // 1. Priority 1: Explicit isolated off-screen Virtual Display.
            if let att = attachments[actor.id],
               att.providerID == "virtual_display",
               let displayID = att.displayID,
               virtualDisplays.displayID(for: actor.id) == displayID {
                let desiredKey = ActiveStreamKey(
                    providerID: "virtual_display",
                    displayID: displayID,
                    windowID: nil,
                    maxEdgePx: maxEdgePx,
                    maxFPS: targetFPS
                )
                if activeStreams[actor.id]?.key == desiredKey {
                    continue
                }
                stopStream(for: actor.id)
                feedStates[actor.id] = ActorSurfaceFeedState(
                    actorID: actor.id,
                    providerID: "virtual_display",
                    tierID: tierID,
                    status: .waitingForFirstFrame,
                    attachmentLabel: att.label,
                    isIsolatedDesktop: true
                )
                let actorID = actor.id
                let token = await captureBackend.startDisplayStream(
                    actorID: actorID,
                    displayID: displayID,
                    label: att.label,
                    maxEdgePx: maxEdgePx,
                    maxFPS: targetFPS,
                    onFrame: { [weak self] frame in
                        Task { @MainActor [weak self] in
                            self?.handleIncomingFrame(frame, tierID: tierID)
                        }
                    },
                    onEnded: { [weak self] reason in
                        Task { @MainActor [weak self] in
                            self?.handleStreamEnded(actorID: actorID, tierID: tierID, reason: reason)
                        }
                    }
                )
                guard !Task.isCancelled else {
                    token?.stop()
                    return
                }
                if let token {
                    activeStreams[actorID] = ActiveStreamEntry(key: desiredKey, token: token)
                } else {
                    frames.removeValue(forKey: actorID)
                    feedStates[actorID] = ActorSurfaceFeedState(
                        actorID: actorID,
                        providerID: registry.fallbackProviderID,
                        tierID: tierID,
                        status: .noAttachedSurface(reason: "Virtual display unavailable to ScreenCaptureKit"),
                        attachmentLabel: att.label,
                        isIsolatedDesktop: false
                    )
                }
                continue
            }

            // 2. Priority 2: Isolated Desktop-Independent Window (pinned or cleanly matched).
            if let candidate = matchedWindows[actor.id] {
                let desiredKey = ActiveStreamKey(
                    providerID: "desktop_independent_window",
                    displayID: nil,
                    windowID: candidate.windowID,
                    maxEdgePx: maxEdgePx,
                    maxFPS: targetFPS
                )
                if activeStreams[actor.id]?.key == desiredKey {
                    continue
                }
                stopStream(for: actor.id)
                let trimmedTitle = candidate.title.trimmingCharacters(in: .whitespacesAndNewlines)
                let label = trimmedTitle.isEmpty ? candidate.appName : "\(candidate.appName) · \(trimmedTitle)"
                feedStates[actor.id] = ActorSurfaceFeedState(
                    actorID: actor.id,
                    providerID: "desktop_independent_window",
                    tierID: tierID,
                    status: .waitingForFirstFrame,
                    attachmentLabel: label,
                    isIsolatedDesktop: false
                )
                let actorID = actor.id
                let token = await captureBackend.startWindowStream(
                    actorID: actorID,
                    candidate: candidate,
                    maxEdgePx: maxEdgePx,
                    maxFPS: targetFPS,
                    onFrame: { [weak self] frame in
                        Task { @MainActor [weak self] in
                            self?.handleIncomingFrame(frame, tierID: tierID)
                        }
                    },
                    onEnded: { [weak self] reason in
                        Task { @MainActor [weak self] in
                            self?.handleStreamEnded(actorID: actorID, tierID: tierID, reason: reason)
                        }
                    }
                )
                guard !Task.isCancelled else {
                    token?.stop()
                    return
                }
                if let token {
                    activeStreams[actorID] = ActiveStreamEntry(key: desiredKey, token: token)
                } else {
                    frames.removeValue(forKey: actorID)
                    feedStates[actorID] = ActorSurfaceFeedState(
                        actorID: actorID,
                        providerID: registry.fallbackProviderID,
                        tierID: tierID,
                        status: .noAttachedSurface(reason: "Window could not be captured"),
                        attachmentLabel: label,
                        isIsolatedDesktop: false
                    )
                }
                continue
            }

            // 3. Honest fallback: no attached virtual display or matching window -> activity_canvas (zero fake frames).
            stopStream(for: actor.id)
            frames.removeValue(forKey: actor.id)
            let reason: String
            if let pinned = attachments[actor.id], pinned.providerID == "desktop_independent_window" {
                reason = "Attached window closed — showing live activity"
            } else {
                reason = "No window or virtual display attached — live activity view"
            }
            feedStates[actor.id] = ActorSurfaceFeedState(
                actorID: actor.id,
                providerID: registry.fallbackProviderID,
                tierID: tierID,
                status: .noAttachedSurface(reason: reason),
                attachmentLabel: nil,
                isIsolatedDesktop: false
            )
        }
    }

    private func handleIncomingFrame(_ frame: ActorSurfaceFrame, tierID: String) {
        guard currentTierID != "dormant" else { return }
        let now = frame.capturedAt
        var history = frameTimestamps[frame.actorID] ?? []
        history.append(now)
        let cutoff = now.addingTimeInterval(-2.0)
        history.removeAll { $0 < cutoff }
        frameTimestamps[frame.actorID] = history

        let measuredFPS: Double
        if history.count >= 2, let first = history.first {
            let dt = max(0.05, now.timeIntervalSince(first))
            measuredFPS = min(60.0, Double(history.count - 1) / dt)
        } else {
            measuredFPS = 1.0
        }

        let prevCount = feedStates[frame.actorID]?.frameCount ?? 0
        let label = attachments[frame.actorID]?.label ?? frame.windowTitle ?? frame.appName
        frames[frame.actorID] = frame
        feedStates[frame.actorID] = ActorSurfaceFeedState(
            actorID: frame.actorID,
            providerID: frame.providerID,
            tierID: tierID,
            status: .streaming(fps: measuredFPS, width: frame.width, height: frame.height),
            attachmentLabel: label,
            isIsolatedDesktop: frame.providerID == "virtual_display",
            lastFrameAt: now,
            frameCount: prevCount + 1
        )
    }

    private func handleStreamEnded(actorID: String, tierID: String, reason: String) {
        activeStreams.removeValue(forKey: actorID)
        frameTimestamps.removeValue(forKey: actorID)
        frames.removeValue(forKey: actorID)
        feedStates[actorID] = ActorSurfaceFeedState(
            actorID: actorID,
            providerID: registry.fallbackProviderID,
            tierID: tierID,
            status: .noAttachedSurface(reason: reason),
            attachmentLabel: nil,
            isIsolatedDesktop: false
        )
    }
}

// MARK: - Zero-Knowledge E2EE Frame Crypto (`k_data` AES-256-GCM, 100% Parity with `e2ee_crypto.mjs`)

public enum LiveShareE2EEError: Error, Equatable, Sendable {
    case invalidRootKey
    case invalidRoomID
    case malformedEnvelope
    case decryptFailed
}

/// Zero-dependency Apple CryptoKit implementation matching `tools/share-live-screens-and-surfaces/do-work/e2ee_crypto.mjs`:
/// - `k_data = HKDF-SHA256(ikm: rootKey, salt: UTF-8(room_id), info: "xdive-data-aead-v1", len: 32)`
/// - 12-byte IV = 4 CSPRNG bytes + 8-byte big-endian monotonic `seq`
/// - AAD = UTF-8(`"\(room_id)|\(surface_id)|\(actor_id)|\(seq)"`)
/// - Ciphertext = `sealed.ciphertext + sealed.tag` (matches WebCrypto AES-GCM output byte-for-byte).
public enum LiveShareE2EECrypto {
    public static let infoData = "xdive-data-aead-v1"

    public static func base64URLEncode(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    public static func base64URLDecode(_ raw: String) throws -> Data {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw LiveShareE2EEError.invalidRootKey }
        var b64 = trimmed
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        let rem = b64.count % 4
        if rem > 0 {
            b64.append(String(repeating: "=", count: 4 - rem))
        }
        guard let decoded = Data(base64Encoded: b64) else {
            throw LiveShareE2EEError.invalidRootKey
        }
        return decoded
    }

    public static func generateRootKey() -> String {
        var bytes = [UInt8](repeating: 0, count: 32)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        return base64URLEncode(Data(bytes))
    }

    public static func deriveDataKey(rootKeyB64Url: String, roomID: String) throws -> SymmetricKey {
        let trimmedRoom = roomID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedRoom.isEmpty else { throw LiveShareE2EEError.invalidRoomID }
        let rootBytes = try base64URLDecode(rootKeyB64Url)
        guard rootBytes.count == 32 else { throw LiveShareE2EEError.invalidRootKey }
        return HKDF<SHA256>.deriveKey(
            inputKeyMaterial: SymmetricKey(data: rootBytes),
            salt: Data(trimmedRoom.utf8),
            info: Data(infoData.utf8),
            outputByteCount: 32
        )
    }

    public static func encryptFrameEnvelope(
        rootKeyB64Url: String,
        roomID: String,
        surfaceID: String,
        actorID: String,
        seq: UInt64,
        plaintext: Data,
        contentType: String = "image/jpeg"
    ) throws -> [String: Any] {
        let key = try deriveDataKey(rootKeyB64Url: rootKeyB64Url, roomID: roomID)
        var ivBytes = [UInt8](repeating: 0, count: 12)
        _ = SecRandomCopyBytes(kSecRandomDefault, 4, &ivBytes)
        var beSeq = seq.bigEndian
        withUnsafeBytes(of: &beSeq) { seqBuf in
            for i in 0..<8 {
                ivBytes[4 + i] = seqBuf[i]
            }
        }
        let ivData = Data(ivBytes)
        let nonce = try AES.GCM.Nonce(data: ivData)
        let aad = Data("\(roomID.trimmingCharacters(in: .whitespacesAndNewlines))|\(surfaceID)|\(actorID)|\(seq)".utf8)
        let sealed = try AES.GCM.seal(plaintext, using: key, nonce: nonce, authenticating: aad)
        var combined = Data(capacity: sealed.ciphertext.count + sealed.tag.count)
        combined.append(sealed.ciphertext)
        combined.append(sealed.tag)

        return [
            "v": 1,
            "alg": "A256GCM",
            "room_id": roomID.trimmingCharacters(in: .whitespacesAndNewlines),
            "surface_id": surfaceID,
            "actor_id": actorID,
            "seq": seq,
            "content_type": contentType,
            "iv_b64": base64URLEncode(ivData),
            "ct_b64": base64URLEncode(combined),
        ]
    }

    public static func decryptFrameEnvelope(
        rootKeyB64Url: String,
        roomID: String,
        envelope: [String: Any]
    ) throws -> Data {
        guard (envelope["v"] as? NSNumber)?.intValue == 1,
              (envelope["alg"] as? String) == "A256GCM",
              let envRoom = envelope["room_id"] as? String,
              envRoom == roomID.trimmingCharacters(in: .whitespacesAndNewlines),
              let surfaceID = envelope["surface_id"] as? String,
              let actorID = envelope["actor_id"] as? String,
              let seqNum = (envelope["seq"] as? NSNumber)?.uint64Value,
              let ivStr = envelope["iv_b64"] as? String,
              let ctStr = envelope["ct_b64"] as? String else {
            throw LiveShareE2EEError.malformedEnvelope
        }
        let key = try deriveDataKey(rootKeyB64Url: rootKeyB64Url, roomID: roomID)
        let ivData = try base64URLDecode(ivStr)
        let combined = try base64URLDecode(ctStr)
        guard ivData.count == 12, combined.count >= 16 else {
            throw LiveShareE2EEError.malformedEnvelope
        }
        let ctLen = combined.count - 16
        let ciphertext = combined.prefix(ctLen)
        let tag = combined.suffix(16)
        let nonce = try AES.GCM.Nonce(data: ivData)
        let aad = Data("\(envRoom)|\(surfaceID)|\(actorID)|\(seqNum)".utf8)
        let box = try AES.GCM.SealedBox(nonce: nonce, ciphertext: ciphertext, tag: tag)
        do {
            return try AES.GCM.open(box, using: key, authenticating: aad)
        } catch {
            throw LiveShareE2EEError.decryptFailed
        }
    }
}

// MARK: - Live Encrypted Frame Producer (`ScreenCaptureKitSurfaceBackend` + `CGDisplayCreateImage` Fallback)

public protocol LiveShareFrameUploader: Sendable {
    func uploadEncryptedFrame(
        signalOrigin: URL,
        roomID: String,
        surfaceID: String,
        hostToken: String,
        payloadJSON: Data
    ) async throws
}

/// The sharing server has no such room any more: it was closed, or the server restarted.
public struct LiveShareRoomClosed: Error {
    public init() {}
}

public final class URLSessionLiveShareFrameUploader: LiveShareFrameUploader, @unchecked Sendable {
    private let session: URLSession

    public init(session: URLSession = .shared) {
        self.session = session
    }

    public func uploadEncryptedFrame(
        signalOrigin: URL,
        roomID: String,
        surfaceID: String,
        hostToken: String,
        payloadJSON: Data
    ) async throws {
        let url = signalOrigin
            .appendingPathComponent("rooms")
            .appendingPathComponent(roomID)
            .appendingPathComponent("frames")
            .appendingPathComponent(surfaceID)
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = 5.0
        req.setValue("application/vnd.xdive.e2ee-frame+json", forHTTPHeaderField: "Content-Type")
        req.setValue("Bearer \(hostToken)", forHTTPHeaderField: "Authorization")
        req.setValue("A256GCM", forHTTPHeaderField: "X-Xdive-E2EE")
        req.httpBody = payloadJSON
        let (_, response) = try await session.data(for: req)
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            if http.statusCode == 404 || http.statusCode == 410 { throw LiveShareRoomClosed() }
            throw NSError(
                domain: "xdive.live-share.producer",
                code: http.statusCode,
                userInfo: [NSLocalizedDescriptionKey: "Frame upload rejected with HTTP \(http.statusCode)"]
            )
        }
    }
}

/// Captures the user's selected screen, display or app via `ScreenCaptureKitSurfaceBackend`
/// (with `CGDisplayCreateImage` fallback when headless/testing), encodes JPEG frames,
/// encrypts each frame with `k_data` (AES-256-GCM), and publishes to `POST /rooms/:id/frames/:surfaceId`.
public final class LiveShareFrameProducer: @unchecked Sendable {
    public struct PublishTarget: Sendable {
        public let signalOrigin: URL
        public let roomID: String
        public let surfaceID: String
        public let actorID: String
        public let hostToken: String
        public let e2eeRootKey: String
        public let scopeID: String
        public let scopeTarget: String?
        public let displayID: CGDirectDisplayID
        public let maxEdgePx: Int
        public let maxFPS: Int

        public init(
            signalOrigin: URL,
            roomID: String,
            surfaceID: String,
            actorID: String,
            hostToken: String,
            e2eeRootKey: String,
            scopeID: String = "entire_screen",
            scopeTarget: String? = nil,
            displayID: CGDirectDisplayID = CGMainDisplayID(),
            maxEdgePx: Int = 1280,
            maxFPS: Int = 4
        ) {
            self.signalOrigin = signalOrigin
            self.roomID = roomID
            self.surfaceID = surfaceID
            self.actorID = actorID
            self.hostToken = hostToken
            self.e2eeRootKey = e2eeRootKey
            self.scopeID = scopeID
            self.scopeTarget = scopeTarget
            self.displayID = displayID
            self.maxEdgePx = max(320, maxEdgePx)
            self.maxFPS = max(1, min(15, maxFPS))
        }
    }

    private let captureBackend: any ActorSurfaceCaptureBackend
    private let uploader: any LiveShareFrameUploader

    private let lock = NSLock()
    private var activeRun: UUID?
    private var onRoomClosed: (@Sendable () -> Void)?
    /// What `onStopped` hears when the sharing server has no such room.
    public static let roomClosed = "room closed"
    private var activeTarget: PublishTarget?
    private var streamToken: ActorSurfaceStreamToken?
    private var retry: Task<Void, Never>?
    private var seqCounter: UInt64 = 0
    private var uploadInFlight: Bool = false
    private var _publishedFrameCount: Int = 0
    private var _isRunning: Bool = false

    public var isRunning: Bool {
        lock.lock()
        defer { lock.unlock() }
        return _isRunning
    }

    public var publishedFrameCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return _publishedFrameCount
    }

    public init(
        captureBackend: any ActorSurfaceCaptureBackend = ScreenCaptureKitSurfaceBackend.forFriends,
        uploader: any LiveShareFrameUploader = URLSessionLiveShareFrameUploader()
    ) {
        self.captureBackend = captureBackend
        self.uploader = uploader
    }

    /// Starts live capture and encrypted frame publication for `target`.
    /// Sends only what was chosen: when that app or display is not there it sends nothing and returns false,
    /// and when the app's window or the room closes it stops and calls `onStopped`.
    @discardableResult
    public func start(
        target: PublishTarget,
        onStopped: (@Sendable (String) -> Void)? = nil,
        onFramePublished: (@Sendable (Int) -> Void)? = nil
    ) async -> Bool {
        stop()
        guard captureBackend.hidesPasswords else { return false }

        let run = UUID()
        lock.lock()
        activeRun = run
        activeTarget = target
        seqCounter = 0
        uploadInFlight = false
        _publishedFrameCount = 0
        _isRunning = true
        lock.unlock()

        let onFrame: @Sendable (ActorSurfaceFrame) -> Void = { [weak self] frame in
            self?.handleCapturedImage(frame.image, onFramePublished: onFramePublished)
        }
        lock.lock()
        onRoomClosed = { [weak self] in
            if self?.stop(run) == true { onStopped?(Self.roomClosed) }
        }
        lock.unlock()
        let chosen = target.scopeTarget?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let token: ActorSurfaceStreamToken?
        if target.scopeID == "window" {
            let window = ActorSurfaceWindowMatcher.window(of: chosen, in: await captureBackend.listWindowCandidates())
            if let window {
                token = await captureBackend.startWindowStream(
                    actorID: target.actorID,
                    candidate: window,
                    maxEdgePx: target.maxEdgePx,
                    maxFPS: target.maxFPS,
                    onFrame: onFrame,
                    onEnded: { [weak self] why in
                        if self?.stop(run) == true { onStopped?(why) }
                    }
                )
            } else {
                token = nil
            }
        } else {
            token = await startDisplay(target, run, onFrame, onStopped)
        }

        // `stop()` may have been called while the stream was starting.
        lock.lock()
        let stillRunning = activeRun == run
        if stillRunning { streamToken = token }
        lock.unlock()
        guard stillRunning else {
            token?.stop()
            return false
        }
        if token == nil { stop() }
        return token != nil
    }

    /// What `onStopped` hears when macOS gives no pictures of the screen any more.
    public static let noPicture = "no picture"
    public var retryGap = 1.0

    private func startDisplay(_ target: PublishTarget, _ run: UUID, _ onFrame: @escaping @Sendable (ActorSurfaceFrame) -> Void,
                              _ onStopped: (@Sendable (String) -> Void)?) async -> ActorSurfaceStreamToken? {
        guard let display = Self.displayID(for: target) else { return nil }
        let chosen = target.scopeTarget?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return await captureBackend.startDisplayStream(
            actorID: target.actorID, displayID: display, label: chosen.isEmpty ? "Shared Screen" : chosen,
            maxEdgePx: target.maxEdgePx, maxFPS: target.maxFPS, onFrame: onFrame,
            onEnded: { [weak self] why in
                guard why == ScreenCaptureKitSurfaceBackend.stoppedInMacOS else { self?.startAgain(target, run, onFrame, onStopped); return }
                if self?.stop(run) == true { onStopped?(why) }
            }
        )
    }

    /// macOS ended the pictures of the screen by itself, for example while it slept. They are asked for again for half a minute, the same
    /// way: friends never get a picture that wasn't checked for passwords.
    private func startAgain(_ target: PublishTarget, _ run: UUID, _ onFrame: @escaping @Sendable (ActorSurfaceFrame) -> Void,
                            _ onStopped: (@Sendable (String) -> Void)?) {
        let task = Task.detached { [weak self] in
            for _ in 0..<30 {
                guard let gap = self?.retryGap else { return }
                try? await Task.sleep(for: .seconds(gap))
                guard let self, !Task.isCancelled else { return }
                guard let token = await self.startDisplay(target, run, onFrame, onStopped) else { continue }
                if !self.keep(token, run) { token.stop() }
                return
            }
            if self?.stop(run) == true { onStopped?(Self.noPicture) }
        }
        lock.lock()
        defer { lock.unlock() }
        guard activeRun == run else { return task.cancel() }
        retry = task
    }

    private func keep(_ token: ActorSurfaceStreamToken, _ run: UUID) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard activeRun == run else { return false }
        streamToken = token
        return true
    }

    /// Stops only if `run` is still the current one; an old stream can end after a new one started.
    private func stop(_ run: UUID) -> Bool {
        lock.lock()
        let current = activeRun == run
        lock.unlock()
        if current { stop() }
        return current
    }

    /// Immediately stops capture and wipes in-memory target secrets.
    public func stop() {
        lock.lock()
        activeRun = nil
        _isRunning = false
        let token = streamToken
        streamToken = nil
        let task = retry
        retry = nil
        activeTarget = nil
        uploadInFlight = false
        lock.unlock()

        task?.cancel()
        token?.stop()
    }

    private func handleCapturedImage(
        _ image: CGImage,
        onFramePublished: (@Sendable (Int) -> Void)?
    ) {
        lock.lock()
        guard _isRunning, let target = activeTarget, !uploadInFlight else {
            lock.unlock()
            return
        }
        uploadInFlight = true
        seqCounter += 1
        let seq = seqCounter
        let closed = onRoomClosed
        lock.unlock()

        let uploaderRef = uploader
        Task.detached(priority: .utility) { [weak self] in
            defer {
                if let self {
                    self.lock.lock()
                    self.uploadInFlight = false
                    self.lock.unlock()
                }
            }
            guard let jpeg = Self.encodeJPEG(image, maxEdgePx: target.maxEdgePx, quality: 0.72) else {
                return
            }
            guard let envelope = try? LiveShareE2EECrypto.encryptFrameEnvelope(
                rootKeyB64Url: target.e2eeRootKey,
                roomID: target.roomID,
                surfaceID: target.surfaceID,
                actorID: target.actorID,
                seq: seq,
                plaintext: jpeg,
                contentType: "image/jpeg"
            ) else {
                return
            }
            let body: [String: Any] = [
                "encrypted": true,
                "envelope": envelope,
            ]
            guard let jsonData = try? JSONSerialization.data(withJSONObject: body) else {
                return
            }
            do {
                try await uploaderRef.uploadEncryptedFrame(
                    signalOrigin: target.signalOrigin,
                    roomID: target.roomID,
                    surfaceID: target.surfaceID,
                    hostToken: target.hostToken,
                    payloadJSON: jsonData
                )
                if let self {
                    self.lock.lock()
                    let stillActive = self._isRunning
                    if stillActive {
                        self._publishedFrameCount += 1
                    }
                    let count = self._publishedFrameCount
                    self.lock.unlock()
                    if stillActive {
                        onFramePublished?(count)
                    }
                }
            } catch is LiveShareRoomClosed {
                closed?()
            } catch {
                // Transient upload failure; next captured frame retries cleanly.
            }
        }
    }

    public static func encodeJPEG(_ image: CGImage, maxEdgePx: Int = 1280, quality: CGFloat = 0.72) -> Data? {
        let srcW = image.width
        let srcH = image.height
        guard srcW > 0, srcH > 0 else { return nil }

        let targetImage: CGImage
        let longest = max(srcW, srcH)
        if longest > maxEdgePx {
            let scale = CGFloat(maxEdgePx) / CGFloat(longest)
            let dstW = max(2, Int((CGFloat(srcW) * scale).rounded()))
            let dstH = max(2, Int((CGFloat(srcH) * scale).rounded()))
            let colorSpace = CGColorSpaceCreateDeviceRGB()
            if let ctx = CGContext(
                data: nil,
                width: dstW,
                height: dstH,
                bitsPerComponent: 8,
                bytesPerRow: 0,
                space: colorSpace,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) {
                ctx.interpolationQuality = .medium
                ctx.draw(image, in: CGRect(x: 0, y: 0, width: dstW, height: dstH))
                targetImage = ctx.makeImage() ?? image
            } else {
                targetImage = image
            }
        } else {
            targetImage = image
        }

        let mutableData = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(mutableData, UTType.jpeg.identifier as CFString, 1, nil) else {
            return nil
        }
        let options: [CFString: Any] = [
            kCGImageDestinationLossyCompressionQuality: quality,
        ]
        CGImageDestinationAddImage(dest, targetImage, options as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return mutableData as Data
    }

    /// The display to send, or nil when the choice is not a display or that display is not connected.
    private static func displayID(for target: PublishTarget) -> CGDirectDisplayID? {
        guard target.scopeID == "display" else {
            return target.scopeID == "entire_screen" ? target.displayID : nil
        }
        let screen = NSScreen.screens.first { screen in
            target.scopeTarget.map { screen.localizedName.localizedCaseInsensitiveCompare($0) == .orderedSame } ?? false
        }
        let number = screen?.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber
        return number.map { CGDirectDisplayID($0.uint32Value) }
    }
}
