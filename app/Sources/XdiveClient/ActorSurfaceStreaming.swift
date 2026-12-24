import AppKit
import Combine
import CoreGraphics
import CoreImage
import CoreMedia
import CoreVideo
import Foundation
import ObjectiveC.runtime
import ScreenCaptureKit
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

/// Safe dynamic Objective-C runtime bridge to macOS `CGVirtualDisplay` APIs.
/// Zero private header imports, zero focus stealing, and clean ARC ownership of every created display.
public final class CoreGraphicsVirtualDisplayBackend: VirtualDisplayBackend, @unchecked Sendable {
    public static let shared = CoreGraphicsVirtualDisplayBackend()

    private let queue = DispatchQueue(label: "ai.xdive.virtual-display", qos: .utility)

    public init() {}

    public var isAvailable: Bool {
        NSClassFromString("CGVirtualDisplay") != nil
            && NSClassFromString("CGVirtualDisplayDescriptor") != nil
            && NSClassFromString("CGVirtualDisplaySettings") != nil
            && NSClassFromString("CGVirtualDisplayMode") != nil
    }

    public func createDisplay(
        actorID: String,
        spec: VirtualDisplaySpec,
        onTerminated: (@Sendable () -> Void)? = nil
    ) -> VirtualDisplayHandle? {
        guard let descriptorClass: AnyClass = NSClassFromString("CGVirtualDisplayDescriptor"),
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

    private var keepOutHandler: (@Sendable (ScreenKeepOutInputs) async -> String?)?
    private var stillHandler: (@Sendable () async -> Void)?

    /// For a whole-screen share: what it does when the owner's keep-out choice changes. Its result is nil, or why it failed.
    /// `still` sends one picture of the screen as it is now, since a screen where nothing moves sends none by itself.
    public func attachKeepOut(_ handler: @escaping @Sendable (ScreenKeepOutInputs) async -> String?, still: (@Sendable () async -> Void)? = nil) {
        lock.lock()
        keepOutHandler = handler
        stillHandler = still
        lock.unlock()
    }

    public func sendStill() async {
        let handler = lock.withLock { _stopped ? nil : stillHandler }
        await handler?()
    }

    /// Applies the owner's keep-out choice to the running share. A failure is returned, and the caller stops the share.
    public func updateKeepOut(_ inputs: ScreenKeepOutInputs) async -> String? {
        lock.lock()
        let handler = keepOutHandler
        let stopped = _stopped
        lock.unlock()
        guard let handler, !stopped else { return nil }
        return await handler(inputs)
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

/// Buffer capture for the room sender: the same ScreenCaptureKit streams, handing over the pixel buffer itself.
public protocol ActorSurfaceBufferCaptureBackend: Sendable {
    func listWindowCandidates() async -> [ActorSurfaceWindowCandidate]
    func startWindowBufferStream(
        actorID: String,
        candidate: ActorSurfaceWindowCandidate,
        maxEdgePx: Int,
        maxFPS: Int,
        onBuffer: @escaping @Sendable (CVPixelBuffer) -> Void,
        onEnded: @escaping @Sendable (String) -> Void
    ) async -> ActorSurfaceStreamToken?
    func startDisplayBufferStream(
        actorID: String,
        displayID: CGDirectDisplayID,
        label: String,
        maxEdgePx: Int,
        maxFPS: Int,
        keepOut: ScreenKeepOutInputs,
        onBuffer: @escaping @Sendable (CVPixelBuffer) -> Void,
        onEnded: @escaping @Sendable (String) -> Void
    ) async -> ActorSurfaceStreamToken?
}

/// Where the adapter sends each complete frame: a CGImage for the hub, or the pixel buffer as it is.
private enum ActorSurfaceOutput {
    case images(@Sendable (ActorSurfaceFrame) -> Void)
    case buffers(@Sendable (CVPixelBuffer) -> Void)

    var isBuffers: Bool {
        if case .buffers = self { return true }
        return false
    }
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
    private let output: ActorSurfaceOutput
    private let filterState: ShareFilterState?
    private let onEnded: @Sendable (String) -> Void

    private let lock = NSLock()
    private var stopped = false
    private var stream: SCStream?

    init(
        actorID: String,
        providerID: String,
        appName: String,
        windowTitle: String?,
        windowID: CGWindowID,
        displayID: CGDirectDisplayID?,
        isIsolatedSurface: Bool,
        output: ActorSurfaceOutput,
        filterState: ShareFilterState? = nil,
        onEnded: @escaping @Sendable (String) -> Void
    ) {
        self.actorID = actorID
        self.filterState = filterState
        self.providerID = providerID
        self.appName = appName
        self.windowTitle = windowTitle
        self.windowID = windowID
        self.displayID = displayID
        self.isIsolatedSurface = isIsolatedSurface
        self.output = output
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

        if let s {
            Task.detached(priority: .utility) {
                try? await s.stopCapture()
            }
        }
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

        // Still on its way when the keep-out choice changed: it may show what is now kept out.
        if filterState?.isFromBefore(CMSampleBufferGetPresentationTimeStamp(sampleBuffer)) == true { return }

        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        if case .buffers(let onBuffer) = output {
            // The room sender takes the pixel buffer as it is: no CGImage is made.
            if CVPixelBufferGetWidth(pixelBuffer) >= 2, CVPixelBufferGetHeight(pixelBuffer) >= 2 {
                onBuffer(pixelBuffer)
            }
            return
        }
        guard case .images(let onFrame) = output else { return }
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
        onEnded(reason)
    }
}

/// Real macOS ScreenCaptureKit backend for isolated `virtual_display` and `desktop_independent_window` streams.
/// Strictly zero focus stealing: never activates apps, never raises windows, never prompts OS permission dialogs.
public final class ScreenCaptureKitSurfaceBackend: ActorSurfaceCaptureBackend, ActorSurfaceBufferCaptureBackend, @unchecked Sendable {
    public static let shared = ScreenCaptureKitSurfaceBackend()

    public init() {}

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
        await startWindow(actorID: actorID, candidate: candidate, maxEdgePx: maxEdgePx, maxFPS: maxFPS, output: .images(onFrame), onEnded: onEnded)
    }

    public func startWindowBufferStream(
        actorID: String,
        candidate: ActorSurfaceWindowCandidate,
        maxEdgePx: Int,
        maxFPS: Int,
        onBuffer: @escaping @Sendable (CVPixelBuffer) -> Void,
        onEnded: @escaping @Sendable (String) -> Void
    ) async -> ActorSurfaceStreamToken? {
        await startWindow(actorID: actorID, candidate: candidate, maxEdgePx: maxEdgePx, maxFPS: maxFPS, output: .buffers(onBuffer), onEnded: onEnded)
    }

    /// The owner's pointer goes into the room's video (buffers), so friends see where the owner points, as a display
    /// share already does. The preview (images) keeps it hidden.
    static func windowShowsCursor(buffers: Bool) -> Bool { buffers }

    private func startWindow(
        actorID: String,
        candidate: ActorSurfaceWindowCandidate,
        maxEdgePx: Int,
        maxFPS: Int,
        output: ActorSurfaceOutput,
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
                points: scWindow.frame.size,
                pixelsPerPoint: CGFloat(filter.pointPixelScale),
                maxEdgePx: maxEdgePx,
                maxFPS: maxFPS,
                showsCursor: Self.windowShowsCursor(buffers: output.isBuffers)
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
                output: output,
                onEnded: onEnded
            )

            let queue = DispatchQueue(label: "ai.xdive.surface.window.\(candidate.windowID)", qos: .userInitiated)
            let stream = SCStream(filter: filter, configuration: config, delegate: adapter)
            try stream.addStreamOutput(adapter, type: .screen, sampleHandlerQueue: queue)
            adapter.attach(stream: stream)

            // Seed one immediate real frame via desktopIndependentWindow screenshot so static windows
            // appear right away even before the window next repaints (still zero focus stealing).
            switch output {
            case .images(let onFrame):
                if let initial = try? await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config),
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
            case .buffers(let onBuffer):
                if let seed = try? await SCScreenshotManager.captureSampleBuffer(contentFilter: filter, configuration: config),
                   !Task.isCancelled, let pixels = CMSampleBufferGetImageBuffer(seed) {
                    onBuffer(pixels)
                }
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
        await startDisplay(actorID: actorID, displayID: displayID, label: label, maxEdgePx: maxEdgePx, maxFPS: maxFPS, keepOut: ScreenKeepOutInputs(), output: .images(onFrame), onEnded: onEnded)
    }

    public func startDisplayBufferStream(
        actorID: String,
        displayID: CGDirectDisplayID,
        label: String,
        maxEdgePx: Int,
        maxFPS: Int,
        keepOut: ScreenKeepOutInputs = ScreenKeepOutInputs(),
        onBuffer: @escaping @Sendable (CVPixelBuffer) -> Void,
        onEnded: @escaping @Sendable (String) -> Void
    ) async -> ActorSurfaceStreamToken? {
        await startDisplay(actorID: actorID, displayID: displayID, label: label, maxEdgePx: maxEdgePx, maxFPS: maxFPS, keepOut: keepOut, output: .buffers(onBuffer), onEnded: onEnded)
    }

    /// The filter a whole-screen share uses. Nothing kept out: today's filter, which leaves out only xDive's own windows.
    /// Something kept out: an including filter over what MAY be shown now, so an app that opens later is not in the
    /// picture until a look has found it. Never the other way round.
    static func shareFilter(
        display: SCDisplay, content: SCShareableContent, keptOut: ScreenKeepOutInputs, ownProcessID: Int32
    ) -> (filter: SCContentFilter, key: String) {
        if keptOut.isEmpty {
            let own = content.windows.filter { $0.owningApplication?.processID == ownProcessID }
            return (SCContentFilter(display: display, excludingWindows: own), "all")
        }
        let apps = content.applications.map {
            ScreenKeepOutApp(processID: $0.processID, bundleID: $0.bundleIdentifier.isEmpty ? nil : $0.bundleIdentifier, name: $0.applicationName)
        }
        let windows = content.windows.compactMap { window -> ScreenKeepOutWindow? in
            guard let pid = window.owningApplication?.processID else { return nil }
            return ScreenKeepOutWindow(windowID: window.windowID, processID: pid, title: window.title ?? "")
        }
        let picture = ScreenKeepOut.picture(apps: apps, windows: windows, keptOut: keptOut, ownProcessID: ownProcessID)
        let shown = content.applications.filter { picture.shownProcessIDs.contains($0.processID) }
        // A window in exceptingWindows is SHOWN when its app is not in the included list (SCStream.h), so only windows of
        // shown apps are listed here. A kept-out window of a kept-out app is therefore never listed, and its app is not shown.
        let left = content.windows.filter { picture.leftOutWindowIDs.contains($0.windowID) }
        return (
            SCContentFilter(display: display, including: shown, exceptingWindows: left),
            "shown:\(picture.shownProcessIDs)|left:\(picture.leftOutWindowIDs)"
        )
    }

    /// Re-builds the share's filter from what may be shown now, and updates the running stream when that changed.
    /// Returns why it failed; the share then stops, and never goes on with the old filter.
    static func updateShareFilter(
        stream: SCStream, displayID: CGDirectDisplayID, keptOut: ScreenKeepOutInputs, ownProcessID: Int32, last: ShareFilterState
    ) async -> String? {
        // Nothing kept out, and the plain filter is what runs: no need to ask the system for every window.
        if keptOut.isEmpty, last.current().key == "all" { return nil }
        guard let content = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false),
              let display = content.displays.first(where: { $0.displayID == displayID }) else {
            return "The screen could not be checked again, so sharing stopped."
        }
        let built = shareFilter(display: display, content: content, keptOut: keptOut, ownProcessID: ownProcessID)
        guard built.key != last.current().key else { return nil }
        do {
            try await stream.updateContentFilter(built.filter)
            last.set(built.filter, key: built.key)
            return nil
        } catch {
            return "The screen's filter could not be updated, so sharing stopped: \(error.localizedDescription)"
        }
    }

    /// The open apps and their windows, for the keep-out list. Empty when screen recording is not allowed.
    public func keepOutCatalog() async -> ScreenKeepOutSnapshot {
        guard hasScreenRecordingAccess,
              let content = try? await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true) else {
            return ScreenKeepOutSnapshot(apps: [], windows: [])
        }
        return ScreenKeepOutSnapshot(
            apps: content.applications.map {
                ScreenKeepOutApp(processID: $0.processID, bundleID: $0.bundleIdentifier.isEmpty ? nil : $0.bundleIdentifier, name: $0.applicationName)
            },
            windows: content.windows.compactMap { window -> ScreenKeepOutWindow? in
                guard let pid = window.owningApplication?.processID else { return nil }
                return ScreenKeepOutWindow(windowID: window.windowID, processID: pid, title: window.title ?? "")
            }
        )
    }

    private func startDisplay(
        actorID: String,
        displayID: CGDirectDisplayID,
        label: String,
        maxEdgePx: Int,
        maxFPS: Int,
        keepOut: ScreenKeepOutInputs,
        output: ActorSurfaceOutput,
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
        let built = Self.shareFilter(display: scDisplay, content: content, keptOut: keepOut, ownProcessID: me)
        let filter = built.filter
        let shareState = ShareFilterState(filter: built.filter, key: built.key)
        let config = Self.streamConfiguration(
            points: CGSize(width: scDisplay.width, height: scDisplay.height),
            pixelsPerPoint: CGFloat(filter.pointPixelScale),
            maxEdgePx: maxEdgePx,
            maxFPS: maxFPS,
            showsCursor: true
        )

        let adapter = IsolatedSCStreamAdapter(
            actorID: actorID,
            providerID: "virtual_display",
            appName: "Virtual Display",
            windowTitle: label,
            windowID: 0,
            displayID: displayID,
            isIsolatedSurface: true,
            output: output,
            filterState: shareState,
            onEnded: onEnded
        )

        do {
            let queue = DispatchQueue(label: "ai.xdive.surface.display.\(displayID)", qos: .userInitiated)
            let stream = SCStream(filter: filter, configuration: config, delegate: adapter)
            try stream.addStreamOutput(adapter, type: .screen, sampleHandlerQueue: queue)
            adapter.attach(stream: stream)

            switch output {
            case .images(let onFrame):
                if let initial = try? await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config),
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
            case .buffers(let onBuffer):
                if let seed = try? await SCScreenshotManager.captureSampleBuffer(contentFilter: filter, configuration: config),
                   !Task.isCancelled, let pixels = CMSampleBufferGetImageBuffer(seed) {
                    onBuffer(pixels)
                }
            }

            guard !Task.isCancelled else {
                adapter.stop()
                return nil
            }

            try await stream.startCapture()
            let token = ActorSurfaceStreamToken {
                adapter.stop()
            }
            // Only a share of a whole screen ever changes its filter; an AI's own display never does.
            token.attachKeepOut({ inputs in
                await Self.updateShareFilter(
                    stream: stream, displayID: displayID, keptOut: inputs, ownProcessID: me, last: shareState
                )
            }, still: {
                guard case .buffers(let onBuffer) = output,
                      let still = try? await SCScreenshotManager.captureSampleBuffer(contentFilter: shareState.current().filter, configuration: config),
                      let pixels = CMSampleBufferGetImageBuffer(still) else { return }
                onBuffer(pixels)
            })
            return token
        } catch {
            adapter.stop()
            return nil
        }
    }

    /// The picture's size in the screen's real pixels, up to the limit. macOS gives sizes in points, and a sharp
    /// screen has two pixels in each: sized by points, text goes out at half its sharpness.
    static func pictureSize(points: CGSize, pixelsPerPoint: CGFloat, maxEdgePx: Int) -> (width: Int, height: Int) {
        let width = max(1, points.width * max(1, pixelsPerPoint))
        let height = max(1, points.height * max(1, pixelsPerPoint))
        let scale = min(1, CGFloat(max(120, maxEdgePx)) / max(width, height))
        return (max(2, Int((width * scale).rounded())), max(2, Int((height * scale).rounded())))
    }

    private static func streamConfiguration(
        points: CGSize,
        pixelsPerPoint: CGFloat,
        maxEdgePx: Int,
        maxFPS: Int,
        showsCursor: Bool
    ) -> SCStreamConfiguration {
        let cfg = SCStreamConfiguration()
        let size = pictureSize(points: points, pixelsPerPoint: pixelsPerPoint, maxEdgePx: maxEdgePx)
        cfg.width = size.width
        cfg.height = size.height
        cfg.pixelFormat = kCVPixelFormatType_32BGRA
        cfg.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(max(1, min(120, maxFPS))))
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
