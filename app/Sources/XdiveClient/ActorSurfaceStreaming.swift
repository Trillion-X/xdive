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
    var size: CGSize { CGSize(width: CGFloat(width), height: CGFloat(height)) }
    /// Nobody gets a bigger one.
    static let biggest = VirtualDisplaySpec(name: "", width: 3840, height: 2160)
    /// How big macOS thinks each one is: a laptop's screen. One as big as a TV it keeps off the desktop until the person says what to
    /// show there, and it remembers that for every screen with the same `productID` (measured on macOS 15.7, Dec 24 2026).
    static let millimeters = CGSize(width: 296, height: 185)

    public init(
        name: String,
        width: UInt32 = 1280,
        height: UInt32 = 800,
        refreshRate: Double = 60.0,
        hiDPI: Bool = false,
        serialNumber: UInt32 = 1,
        vendorID: UInt32 = 0x5844, // "XD"
        productID: UInt32 = 0x4431 // "D1"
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

    var screen: AnyObject? { lock.withLock { retainedObject } }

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
    /// The same screen in another size. It never goes away in between, and macOS notes nothing new.
    func resize(_ handle: VirtualDisplayHandle, width: UInt32, height: UInt32) -> VirtualDisplayHandle?
    /// True when each of them has its size, and touches the other screens at corners only, so the person's pointer can't slide off
    /// their screen onto one.
    func standAside(_ handles: [VirtualDisplayHandle]) -> Bool
    /// Makes it so, all in one change: every change of the screens holds up every open app. macOS ignores it until they are really
    /// there.
    func putAside(_ handles: [VirtualDisplayHandle])
}

extension VirtualDisplayBackend {
    public func standAside(_ handles: [VirtualDisplayHandle]) -> Bool { true }
    public func putAside(_ handles: [VirtualDisplayHandle]) {}
    public func resize(_ handle: VirtualDisplayHandle, width: UInt32, height: UInt32) -> VirtualDisplayHandle? { nil }
}

/// Safe dynamic Objective-C runtime bridge to macOS `CGVirtualDisplay` APIs.
/// Zero private header imports, zero focus stealing, and clean ARC ownership of every created display.
public final class CoreGraphicsVirtualDisplayBackend: VirtualDisplayBackend, @unchecked Sendable {
    public static let shared = CoreGraphicsVirtualDisplayBackend()

    private let queue = DispatchQueue(label: "ai.xdive.virtual-display", qos: .utility)
    private let settingsURL: URL?

    public init(settingsURL: URL? = nil) {
        self.settingsURL = settingsURL
    }

    public var isAvailable: Bool {
        let enabled = settingsURL.map { AIDesktops.areOn(at: $0) } ?? AIDesktops.areOn
        return enabled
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
        // As big as one can get, and the same for each, so another size is still the same screen to macOS.
        let most = VirtualDisplaySpec.biggest
        Self.setUInt32(descriptor, selector: "setMaxPixelsWide:", value: most.width)
        Self.setUInt32(descriptor, selector: "setMaxPixelsHigh:", value: most.height)

        Self.setCGSize(descriptor, selector: "setSizeInMillimeters:", value: VirtualDisplaySpec.millimeters)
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

        guard let settings = Self.settings(for: spec, settingsClass: settingsClass, modeClass: modeClass),
              let display = Self.createVirtualDisplay(displayClass: displayClass, descriptor: descriptor),
              Self.applySettings(display: display, settings: settings) else { return nil }

        let displayID = Self.getDisplayID(display: display)
        guard displayID != 0 else {
            return nil
        }

        return VirtualDisplayHandle(
            actorID: actorID,
            displayID: displayID,
            spec: spec,
            retainedObject: display
        )
    }

    private static func settings(for spec: VirtualDisplaySpec, settingsClass: AnyClass, modeClass: AnyClass) -> AnyObject? {
        guard let mode = createMode(modeClass: modeClass, width: spec.width, height: spec.height, refreshRate: spec.refreshRate),
              let settings = allocAndInit(settingsClass) else { return nil }
        setUInt32(settings, selector: "setHiDPI:", value: spec.hiDPI ? 1 : 0)
        setObject(settings, selector: "setModes:", value: [mode] as NSArray)
        return settings
    }

    public func resize(_ handle: VirtualDisplayHandle, width: UInt32, height: UInt32) -> VirtualDisplayHandle? {
        let was = handle.spec
        let spec = VirtualDisplaySpec(name: was.name, width: width, height: height, refreshRate: was.refreshRate, hiDPI: was.hiDPI, serialNumber: was.serialNumber, vendorID: was.vendorID, productID: was.productID)
        guard isAvailable, let display = handle.screen, let settingsClass: AnyClass = NSClassFromString("CGVirtualDisplaySettings"),
              let modeClass: AnyClass = NSClassFromString("CGVirtualDisplayMode"),
              let settings = Self.settings(for: spec, settingsClass: settingsClass, modeClass: modeClass),
              Self.applySettings(display: display, settings: settings) else { return nil }
        return VirtualDisplayHandle(actorID: handle.actorID, displayID: handle.displayID, spec: spec, retainedObject: display, createdAt: handle.createdAt)
    }

    public func standAside(_ handles: [VirtualDisplayHandle]) -> Bool {
        let screens = Self.onlineDisplays()
        return handles.allSatisfy { handle in
            guard let here = screens[handle.displayID], here.size == handle.spec.size else { return false }
            return !screens.contains { $0.key != handle.displayID && Self.shareAnEdge(here, $0.value) }
        }
    }

    public func putAside(_ handles: [VirtualDisplayHandle]) {
        let ours = Set(handles.map(\.displayID))
        var there = Self.onlineDisplays().filter { !ours.contains($0.key) }.map(\.value)
        var config: CGDisplayConfigRef?
        guard CGBeginDisplayConfiguration(&config) == .success, let config else { return }
        // Always in the same order, so each one keeps its corner when another comes.
        for handle in handles {
            let origin = Self.offscreenOrigin(for: handle.spec, existingBounds: there)
            guard CGConfigureDisplayOrigin(config, handle.displayID, origin.x, origin.y) == .success else {
                CGCancelDisplayConfiguration(config)
                return
            }
            // A screen macOS knows comes back in the size it had last (measured Dec 24 2026), so it is told the one it should have.
            if CGDisplayBounds(handle.displayID).size != handle.spec.size, let mode = Self.mode(of: handle) {
                CGConfigureDisplayWithDisplayMode(config, handle.displayID, mode, nil)
            }
            there.append(CGRect(origin: CGPoint(x: CGFloat(origin.x), y: CGFloat(origin.y)), size: handle.spec.size))
        }
        CGCompleteDisplayConfiguration(config, .forSession)
    }

    private static func mode(of handle: VirtualDisplayHandle) -> CGDisplayMode? {
        let modes = CGDisplayCopyAllDisplayModes(handle.displayID, [kCGDisplayShowDuplicateLowResolutionModes: true] as CFDictionary) as? [CGDisplayMode]
        return modes?.first { $0.width == Int(handle.spec.width) && $0.height == Int(handle.spec.height) && $0.pixelWidth == $0.width }
    }

    /// Side by side, or one over the other. Two that only touch at a corner don't.
    static func shareAnEdge(_ a: CGRect, _ b: CGRect) -> Bool {
        let both = a.insetBy(dx: -1, dy: -1).intersection(b)
        return !both.isNull && max(both.width, both.height) > 2
    }

    /// Down and to the left of the leftmost screen, corner to corner. macOS keeps it there (measured Dec 24 2026 with three).
    public static func offscreenOrigin(for spec: VirtualDisplaySpec, existingBounds: [CGRect]) -> (x: Int32, y: Int32) {
        let next = existingBounds.min { ($0.minX, -$0.maxY) < ($1.minX, -$1.maxY) } ?? .zero
        return (Int32(next.minX.rounded(.down)) - Int32(spec.width), Int32(next.maxY.rounded(.up)))
    }

    private static func onlineDisplays() -> [CGDirectDisplayID: CGRect] {
        var ids = [CGDirectDisplayID](repeating: 0, count: 32)
        var count: UInt32 = 0
        guard CGGetOnlineDisplayList(UInt32(ids.count), &ids, &count) == .success else { return [:] }
        return Dictionary(ids.prefix(Int(count)).map { ($0, CGDisplayBounds($0)) }, uniquingKeysWith: { first, _ in first })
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

// MARK: - Open-DATA Surface Attachment, Live Frame, and Honest Feed State

/// Explicit binding between an actor and an isolated surface provider.
/// Uses open string `providerID` values from `tools/capture-the-screen/read-data/surface-providers.json`.
public struct ActorSurfaceAttachment: Codable, Equatable, Sendable {
    public let actorID: String
    public let providerID: String
    public let windowID: CGWindowID?
    public let label: String
    public let isolatesUserDesktop: Bool
    public let attachedAt: Date

    public init(
        actorID: String,
        providerID: String,
        windowID: CGWindowID? = nil,
        label: String,
        isolatesUserDesktop: Bool,
        attachedAt: Date = Date()
    ) {
        self.actorID = actorID
        self.providerID = providerID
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

/// The newest picture of one desktop or window. Only the view that shows it hears of the next one, so nothing around it is drawn again.
@MainActor
public final class LivePicture: ObservableObject {
    @Published public var image: CGImage
    public init(_ image: CGImage) { self.image = image }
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

    /// Nothing but the next picture came.
    public func looksLike(_ other: Self) -> Bool {
        let sameStatus = if case .streaming(_, let width, let height) = status, case .streaming(_, let otherWidth, let otherHeight) = other.status {
            width == otherWidth && height == otherHeight
        } else { status == other.status }
        return sameStatus && providerID == other.providerID && tierID == other.tierID && attachmentLabel == other.attachmentLabel && isIsolatedDesktop == other.isIsolatedDesktop
    }

    public var isLiveStreaming: Bool {
        if case .streaming = status { return true }
        return false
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
    /// Whether the passwords on the screen can be found. If not, nothing is recorded for others.
    var hidesPasswords: Bool { get }
    func listWindowCandidates() async -> [ActorSurfaceWindowCandidate]
    func startWindowBufferStream(
        actorID: String,
        candidate: ActorSurfaceWindowCandidate,
        maxEdgePx: Int,
        maxFPS: Int,
        onBuffer: @escaping @Sendable (CVPixelBuffer, UInt64) -> Void,
        onEnded: @escaping @Sendable (String) -> Void
    ) async -> ActorSurfaceStreamToken?
    func startDisplayBufferStream(
        actorID: String,
        displayID: CGDirectDisplayID,
        label: String,
        maxEdgePx: Int,
        maxFPS: Int,
        keepOut: ScreenKeepOutInputs,
        onBuffer: @escaping @Sendable (CVPixelBuffer, UInt64) -> Void,
        onEnded: @escaping @Sendable (String) -> Void
    ) async -> ActorSurfaceStreamToken?
}

/// Where the adapter sends each complete frame.
enum ActorSurfaceOutput {
    /// For this person's own eyes: a CGImage for the hub, or the pixel buffer itself.
    case images(@Sendable (ActorSurfaceFrame) -> Void)
    case own(@Sendable (CVPixelBuffer) -> Void)
    /// For others, black where they must not look.
    case buffers(@Sendable (CVPixelBuffer, UInt64) -> Void)

    var isBuffers: Bool { onBuffer != nil }
    var isOwnPreview: Bool { if case .own = self { return true }; return false }
    var onBuffer: (@Sendable (CVPixelBuffer, UInt64) -> Void)? { if case .buffers(let onBuffer) = self { onBuffer } else { nil } }
}

/// Dedicated `SCStream` output + delegate that converts only `.complete` dirty frames
/// off-main-thread and never activates, raises, or focuses any target window.
final class IsolatedSCStreamAdapter: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    private let actorID: String
    private let providerID: String
    private let appName: String
    private let windowTitle: String?
    private let windowID: CGWindowID
    private let displayID: CGDirectDisplayID?
    private let isIsolatedSurface: Bool
    private let ciContext = CIContext(options: [.cacheIntermediates: false])
    private let output: ActorSurfaceOutput
    private let safe: SafePictures?
    private let isDisplayFrameHeld: @Sendable (UInt64) -> Bool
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
        safe: SafePictures?,
        isDisplayFrameHeld: @escaping @Sendable (UInt64) -> Bool = { _ in false },
        onEnded: @escaping @Sendable (String) -> Void
    ) {
        self.actorID = actorID
        self.safe = safe
        self.isDisplayFrameHeld = isDisplayFrameHeld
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

        safe?.close()
        if let s {
            Task.detached(priority: .utility) {
                try? await s.stopCapture()
            }
        }
    }

    /// A picture of how it looks now. By itself none comes while nothing changes.
    func getNewer(_ filter: () -> SCContentFilter, _ config: SCStreamConfiguration) async {
        let asked = DispatchTime.now().uptimeNanoseconds
        guard let still = try? await SCScreenshotManager.captureSampleBuffer(contentFilter: filter(), configuration: config), !Task.isCancelled else { return }
        if let safe { return safe.take(still, asked: asked) }
        if case .own(let onBuffer) = output, let pixels = CMSampleBufferGetImageBuffer(still) {
            OwnWindows.publishScreenCapture(at: asked, allowed: { !isDisplayFrameHeld(asked) }) { onBuffer(pixels) }
        }
    }

    /// Nothing more goes out, and whoever shares hears why.
    func end(_ why: String) {
        let isOver = lock.withLock { stopped }
        stop()
        if !isOver { onEnded(why) }
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        if type == .screen { take(sampleBuffer) }
    }

    /// One for others goes out only through the check for passwords (`safe`).
    func take(_ sampleBuffer: CMSampleBuffer) {
        lock.lock()
        let isStopped = stopped
        lock.unlock()
        let shown = SafePictures.nanoseconds(CMSampleBufferGetPresentationTimeStamp(sampleBuffer))
        guard !isStopped, !OwnWindows.holdsScreensWindow(windowID, captured: shown) else { return }

        // Only process complete dirty frames — never emit blank/idle/suspended frames.
        if let attachmentsArray = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
           let attachments = attachmentsArray.first,
           let statusRaw = attachments[.status] as? Int,
           let status = SCFrameStatus(rawValue: statusRaw),
           status != .complete {
            return
        }

        if let safe { return safe.add(sampleBuffer) }
        guard !isDisplayFrameHeld(shown), let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        if case .own(let onBuffer) = output {
            OwnWindows.publishScreenCapture(at: shown, allowed: { !isDisplayFrameHeld(shown) }) { onBuffer(pixelBuffer) }
            return
        }
        guard case .images(let onFrame) = output else { return }
        let ciImage = CIImage(cvPixelBuffer: pixelBuffer)
        let extent = ciImage.extent
        guard extent.width >= 2, extent.height >= 2,
              let cgImage = ciContext.createCGImage(ciImage, from: extent) else {
            return
        }
        if providerID == "desktop_independent_window", ActorSurfaceGlanceCapturer.isMostlyBlankOrBlack(cgImage) {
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
        OwnWindows.publishScreenCapture(at: shown, allowed: {
            !isDisplayFrameHeld(shown) && !OwnWindows.holdsScreensWindow(windowID, captured: shown)
        }) { onFrame(frame) }
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        lock.lock()
        let wasStopped = stopped
        stopped = true
        self.stream = nil
        lock.unlock()
        safe?.close()
        guard !wasStopped else { return }
        let reason = providerID == "virtual_display"
            ? "Virtual display disconnected"
            : "Attached window closed or unavailable"
        onEnded(ScreenCaptureKitSurfaceBackend.isEndedByItself(error) ? reason : ScreenCaptureKitSurfaceBackend.stoppedInMacOS)
    }
}

/// Real macOS ScreenCaptureKit backend for isolated `virtual_display` and `desktop_independent_window` streams.
/// Strictly zero focus stealing: never activates apps, never raises windows, never prompts OS permission dialogs.
public final class ScreenCaptureKitSurfaceBackend: ActorSurfaceCaptureBackend, ActorSurfaceBufferCaptureBackend, @unchecked Sendable {
    public static let shared = ScreenCaptureKitSurfaceBackend()
    /// Why a recording ended: the person stopped it with macOS's own button. It never begins again by itself then.
    public static let stoppedInMacOS = "You stopped it in macOS"

    public init() {}

    /// Whether macOS says for sure that nobody stopped a recording: its own service fell over, there is nothing left to record, or the
    /// system ended it, as when the screen sleeps. Everything else counts as the person's own stop.
    static func isEndedByItself(_ error: Error) -> Bool {
        let error = error as NSError
        // -3804 and -3805: no line to macOS's recorder any more. -3811: it failed inside. -3813 to -3815: no window, no display, nothing to
        // record. -3821: "stopped by the system". The person's own stop is -3817, and -3801 says that they don't allow it.
        return error.domain == SCStreamErrorDomain && [-3804, -3805, -3811, -3813, -3814, -3815, -3821].contains(error.code)
    }

    public var hasScreenRecordingAccess: Bool {
        CGPreflightScreenCaptureAccess()
    }

    public var hidesPasswords: Bool { AXPermission.trusted }

    public func listWindowCandidates() async -> [ActorSurfaceWindowCandidate] {
        guard hasScreenRecordingAccess else { return [] }
        do {
            // `onScreenWindowsOnly: false` discovers occluded/background windows cleanly without raising them.
            let content = try await ScreenCapturer.screenContent(desktop: false)
            return ActorSurfaceWindowCandidate.all(in: content)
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
        onBuffer: @escaping @Sendable (CVPixelBuffer, UInt64) -> Void,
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
        guard hasScreenRecordingAccess, !Task.isCancelled else { return nil }

        do {
            let content = try await ScreenCapturer.screenContent(desktop: false)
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
                showsCursor: Self.windowShowsCursor(buffers: output.isBuffers),
                isForOthers: output.isBuffers
            )

            let trimmedTitle = candidate.title.trimmingCharacters(in: .whitespacesAndNewlines)
            let queue = DispatchQueue(label: "ai.xdive.surface.window.\(candidate.windowID)", qos: .userInitiated)
            let safe = output.onBuffer.map {
                SafePictures(.window(candidate.windowID, of: scWindow.owningApplication?.processID ?? 0), queue: queue,
                             isFromBefore: { OwnWindows.holdsScreensWindow(candidate.windowID, captured: $0) },
                             onPicture: $0)
            }
            let adapter = IsolatedSCStreamAdapter(
                actorID: actorID,
                providerID: "desktop_independent_window",
                appName: candidate.appName,
                windowTitle: trimmedTitle.isEmpty ? nil : trimmedTitle,
                windowID: candidate.windowID,
                displayID: nil,
                isIsolatedSurface: true,
                output: output,
                safe: safe,
                onEnded: onEnded
            )

            safe?.gate.getNewer = { [weak adapter] isOver in
                Task {
                    await adapter?.getNewer({ filter }, config)
                    isOver()
                }
            }

            let stream = SCStream(filter: filter, configuration: config, delegate: adapter)
            try stream.addStreamOutput(adapter, type: .screen, sampleHandlerQueue: queue)
            adapter.attach(stream: stream)

            // Seed one immediate real frame via desktopIndependentWindow screenshot so static windows
            // appear right away even before the window next repaints (still zero focus stealing).
            switch output {
            case .images(let onFrame):
                let asked = DispatchTime.now().uptimeNanoseconds
                if let initial = try? await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config),
                   !Task.isCancelled, !OwnWindows.holdsScreensWindow(candidate.windowID, captured: asked),
                   !ActorSurfaceGlanceCapturer.isMostlyBlankOrBlack(initial) {
                    OwnWindows.publishScreenCapture(at: asked, allowed: {
                        !OwnWindows.holdsScreensWindow(candidate.windowID, captured: asked)
                    }) { onFrame(ActorSurfaceFrame(
                        actorID: actorID,
                        providerID: "desktop_independent_window",
                        image: initial,
                        appName: candidate.appName,
                        windowTitle: trimmedTitle.isEmpty ? nil : trimmedTitle,
                        windowID: candidate.windowID,
                        displayID: nil,
                        capturedAt: Date(),
                        isIsolatedSurface: true
                    )) }
                }
            case .own, .buffers:
                await adapter.getNewer({ filter }, config)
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
        onBuffer: @escaping @Sendable (CVPixelBuffer, UInt64) -> Void,
        onEnded: @escaping @Sendable (String) -> Void
    ) async -> ActorSurfaceStreamToken? {
        await startDisplay(actorID: actorID, displayID: displayID, label: label, maxEdgePx: maxEdgePx, maxFPS: maxFPS, keepOut: keepOut, output: .buffers(onBuffer), onEnded: onEnded)
    }

    /// One of your own screens, for your own eyes. Your pointer is not in it: it is over it already.
    public func startOwnScreen(
        _ displayID: CGDirectDisplayID, maxEdgePx: Int, maxFPS: Int, onBuffer: @escaping @Sendable (CVPixelBuffer) -> Void,
        onEnded: @escaping @Sendable () -> Void
    ) async -> ActorSurfaceStreamToken? {
        await startDisplay(actorID: "", displayID: displayID, label: "", maxEdgePx: maxEdgePx, maxFPS: maxFPS, keepOut: ScreenKeepOutInputs(),
                           output: .own(onBuffer), showsPointer: false, onEnded: { _ in onEnded() })
    }

    /// The filter a whole-screen share uses. Nothing kept out: everything but xDive's own windows and the apps that keep the
    /// person's passwords. Something kept out: an including filter over what MAY be shown now, so an app that opens later is not
    /// in the picture until a look has found it. Never the other way round.
    static func shareFilter(
        display: SCDisplay, content: SCShareableContent, keptOut: ScreenKeepOutInputs, ownProcessID: Int32, isForOthers: Bool = true,
        excludeOwnProcess: Bool = false
    ) -> ShareFilter {
        let managers = isForOthers ? PasswordManagers.among(content.applications.map(\.processID), but: keptOut.shownManagers) : []
        var keptOut = keptOut
        let protected = OwnWindows.screensCaptureProtection().ids
        keptOut.windowIDs.formUnion(protected)
        if isForOthers {
            keptOut.bundleIDs.formUnion(content.applications.filter { managers.contains($0.processID) }.map(\.bundleIdentifier))
        }
        let apps = content.applications.map {
            ScreenKeepOutApp(processID: $0.processID, bundleID: $0.bundleIdentifier.isEmpty ? nil : $0.bundleIdentifier, name: $0.applicationName)
        }
        let windows = content.windows.compactMap { window -> ScreenKeepOutWindow? in
            guard let pid = window.owningApplication?.processID else { return nil }
            return ScreenKeepOutWindow(windowID: window.windowID, processID: pid, title: window.title ?? "")
        }
        let actorScope = isForOthers ? "share" : "owner_ai"
        let picture = ScreenKeepOut.picture(apps: apps, windows: windows, keptOut: keptOut, ownProcessID: ownProcessID, actorScope: actorScope,
                                            excludeOwnProcess: excludeOwnProcess)
        let (may, out) = (Set(picture.shownProcessIDs), Set(picture.leftOutWindowIDs))
        let shown = content.applications.filter { may.contains($0.processID) }
        // A window in exceptingWindows is SHOWN when its app is not in the included list (SCStream.h), so only windows of
        // shown apps are listed here. A kept-out window of a kept-out app is therefore never listed, and its app is not shown.
        let left = content.windows.filter { out.contains($0.windowID) }
        let covered = may.contains(ownProcessID) ? protected.intersection(out) : protected
        return ShareFilter(
            filter: SCContentFilter(display: display, including: shown, exceptingWindows: left),
            key: "shown:\(picture.shownProcessIDs)|left:\(picture.leftOutWindowIDs)|private:\(covered.sorted())",
            protectedOwnWindows: covered
        ) { !may.contains($0.pid) || out.contains($0.id) }
    }

    /// What says that a filter shows everything but xDive and these.
    private static func plainKey(_ managers: Set<pid_t>) -> String { "all but \(managers.sorted())" }

    /// Re-builds the share's filter from what may be shown now, and updates the running stream when that changed. `keptOut`: the owner
    /// chose something else. One such change at a time, so a late one never brings back what an earlier choice showed.
    /// Returns why it failed; the share then stops, and never goes on with the old filter.
    static func updateShareFilter(
        stream: SCStream, displayID: CGDirectDisplayID, keptOut: ScreenKeepOutInputs? = nil, ownProcessID: Int32, last: ShareFilterState,
        isForOthers: Bool, excludeOwnProcess: Bool
    ) async -> String? {
        if let keptOut { last.keptOut = keptOut }
        return await last.inTurn {
            let keptOut = last.keptOut
            // Nothing kept out, and the plain filter is what runs: no need to ask the system for every window.
            if keptOut.isEmpty, last.current().key == plainKey(PasswordManagers.running(but: keptOut.shownManagers)) { return nil }
            guard let content = try? await ScreenCapturer.screenContent(),
                  let display = content.displays.first(where: { $0.displayID == displayID }) else {
                return "The screen could not be checked again, so sharing stopped."
            }
            let built = shareFilter(display: display, content: content, keptOut: keptOut, ownProcessID: ownProcessID,
                                    isForOthers: isForOthers, excludeOwnProcess: excludeOwnProcess)
            guard built.key != last.current().key else { return nil }
            do {
                try await stream.updateContentFilter(built.filter)
                await last.set(built)
                return nil
            } catch {
                return "The screen's filter could not be updated, so sharing stopped: \(error.localizedDescription)"
            }
        }
    }

    /// The open apps and their windows, for the keep-out list. Empty when screen recording is not allowed.
    public func keepOutCatalog() async -> ScreenKeepOutSnapshot {
        guard hasScreenRecordingAccess,
              let content = try? await ScreenCapturer.screenContent(desktop: false, onScreenOnly: true) else {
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
        showsPointer: Bool = true,
        onEnded: @escaping @Sendable (String) -> Void
    ) async -> ActorSurfaceStreamToken? {
        guard hasScreenRecordingAccess, !Task.isCancelled else { return nil }

        // A freshly created CGVirtualDisplay can take ~50-150ms to surface in SCShareableContent.
        var matchedDisplay: SCDisplay?
        var latestContent: SCShareableContent?
        for attempt in 0..<6 {
            guard !Task.isCancelled else { return nil }
            if let content = try? await ScreenCapturer.screenContent() {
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
        // The room displays this very stream. Exclude its process before the room appears, so it cannot feed back into itself.
        let built = Self.shareFilter(display: scDisplay, content: content, keptOut: keepOut, ownProcessID: me, isForOthers: output.isBuffers,
                                     excludeOwnProcess: output.isOwnPreview)
        let filter = built.filter
        let shareState = ShareFilterState(built, keptOut: keepOut)
        let config = Self.streamConfiguration(
            points: CGSize(width: scDisplay.width, height: scDisplay.height),
            pixelsPerPoint: CGFloat(filter.pointPixelScale),
            maxEdgePx: maxEdgePx,
            maxFPS: maxFPS,
            showsCursor: showsPointer,
            isForOthers: output.isBuffers
        )

        let queue = DispatchQueue(label: "ai.xdive.surface.display.\(displayID)", qos: .userInitiated)
        // Still on its way when the keep-out choice changed: such a picture may show what is now kept out.
        let safe = output.onBuffer.map { SafePictures(.display(displayID), queue: queue, isLeftOut: shareState.isLeftOut, isFromBefore: shareState.isFromBefore, onPicture: $0) }
        let adapter = IsolatedSCStreamAdapter(
            actorID: actorID,
            providerID: "virtual_display",
            appName: "Virtual Display",
            windowTitle: label,
            windowID: 0,
            displayID: displayID,
            isIsolatedSurface: true,
            output: output,
            safe: safe,
            isDisplayFrameHeld: shareState.isFromBefore,
            onEnded: onEnded
        )

        do {
            let stream = SCStream(filter: filter, configuration: config, delegate: adapter)
            safe?.gate.getNewer = { [weak adapter] isOver in
                Task {
                    await adapter?.getNewer({ shareState.current().filter }, config)
                    isOver()
                }
            }
            shareState.follow = { [weak adapter, weak stream] in
                guard let adapter, let stream else { return }
                if let why = await Self.updateShareFilter(stream: stream, displayID: displayID, ownProcessID: me, last: shareState,
                                                          isForOthers: output.isBuffers, excludeOwnProcess: output.isOwnPreview) { return adapter.end(why) }
                await adapter.getNewer({ shareState.current().filter }, config)
            }
            try stream.addStreamOutput(adapter, type: .screen, sampleHandlerQueue: queue)
            adapter.attach(stream: stream)

            switch output {
            case .images(let onFrame):
                let asked = DispatchTime.now().uptimeNanoseconds
                if let initial = try? await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config),
                   !Task.isCancelled, !shareState.isFromBefore(asked),
                   !ActorSurfaceGlanceCapturer.isMostlyBlankOrBlack(initial) {
                    OwnWindows.publishScreenCapture(at: asked, allowed: { !shareState.isFromBefore(asked) }) {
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
                    )) }
                }
            case .own, .buffers:
                await adapter.getNewer({ shareState.current().filter }, config)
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
                    stream: stream, displayID: displayID, keptOut: inputs, ownProcessID: me, last: shareState,
                    isForOthers: output.isBuffers, excludeOwnProcess: output.isOwnPreview
                )
            }, still: { await adapter.getNewer({ shareState.current().filter }, config) })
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
        showsCursor: Bool,
        isForOthers: Bool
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
        if isForOthers {
            // As the video chip takes it. A program that isn't told which colours these are takes them for the ones they are.
            cfg.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
            cfg.colorMatrix = CGDisplayStream.yCbCrMatrix_ITU_R_601_4
            cfg.colorSpaceName = CGColorSpace.sRGB
            cfg.queueDepth = 5  // up to three are held: one that is asked about, one at the chip, and the last one shown
        }
        return cfg
    }
}

/// ONE canonical source of truth for whether an actor genuinely owns a live screen
/// and which computer(s) the actor is running on (`on this Mac`, `on Mac 2`, `on Studio Mac and Build 1`).
/// Shared across the Wall grid, `"Without a screen"`, `ActorHoverGlanceCard`, `ActorHoverGlanceController`,
/// and `ActorSurfaceGlanceCapturer` (L029 / L043 / L100).
public struct ActorScreenTruth: Equatable, Sendable {
    public enum ScreenSource: Equatable, Sendable {
        case none
        case virtualDesktop(desktopID: String, displayID: CGDirectDisplayID?, name: String)
        case attachedWindow(windowID: CGWindowID, label: String)
        case remoteComputer(computerID: String, computerName: String)
    }

    public let source: ScreenSource
    /// Host computer names in priority order, e.g. `["this Mac"]`, `["Mac 2"]`, `["Studio Mac", "Build 1"]`.
    public let computerNames: [String]
    /// Hardware SF Symbol matching the actor's primary host computer (`laptopcomputer`, `desktopcomputer`, `server.rack`).
    public let computerSymbol: String

    public init(
        source: ScreenSource = .none,
        computerNames: [String] = [],
        computerSymbol: String = "laptopcomputer"
    ) {
        self.source = source
        self.computerNames = computerNames
        self.computerSymbol = computerSymbol
    }

    public var hasOwnScreen: Bool { source != .none }

    /// Plain-English host computer phrase matching the Wall row (`"on this Mac"`, `"on Mac 2"`, `"on Studio Mac and Build 1"`).
    public var computerLabel: String? {
        guard !computerNames.isEmpty else { return nil }
        if computerNames.count == 1 { return "on \(computerNames[0])" }
        return "on " + computerNames.dropLast().joined(separator: ", ") + " and " + (computerNames.last ?? "")
    }
}

// MARK: - The live pictures

/// Every live picture on this computer: the AIs' desktops, and the windows of the AIs that have none.
/// Only what somebody looks at is captured. With nothing to show it captures nothing.
@MainActor
public final class ActorSurfaceStreamHub: ObservableObject {
    public static let shared = ActorSurfaceStreamHub(computers: OwnComputers(following: OwnComputer.file))

    private struct ActiveStreamKey: Equatable {
        let displayID: CGDirectDisplayID?
        let windowID: CGWindowID?
        let maxEdgePx: Int
        let maxFPS: Int
    }

    private struct ActiveStreamEntry {
        let key: ActiveStreamKey
        let token: ActorSurfaceStreamToken
    }

    /// Pictures and their state, by desktop id or, for an AI's window, by the AI's id.
    @Published public private(set) var frames: [String: ActorSurfaceFrame] = [:]
    @Published public private(set) var feedStates: [String: ActorSurfaceFeedState] = [:]
    /// The windows a person chose to show for an AI.
    @Published public private(set) var attachments: [String: ActorSurfaceAttachment] = [:]
    @Published public private(set) var availableWindows: [ActorSurfaceWindowCandidate] = []
    @Published public private(set) var screenRecordingGranted: Bool
    /// The screens friends share with this computer now. Whoever receives them says which.
    @Published public var shared: [SharedScreen] = []
    /// Everybody in the room with the person, also those who share nothing.
    @Published public var friends: [RoomFriend] = []

    public let registry: ActorSurfaceProviderRegistry
    public let desktops: AIDesktops
    /// The person's own computers. None, unless somebody hands them in.
    public let computers: OwnComputers
    private let captureBackend: any ActorSurfaceCaptureBackend

    private var activeStreams: [String: ActiveStreamEntry] = [:]
    private var frameTimestamps: [String: [Date]] = [:]
    private var reconcileTask: Task<Void, Never>?
    private var nextCaptureID: UInt64 = 0
    /// Includes starts waiting for ScreenCaptureKit as well as active captures.
    private var captureIDs: [String: UInt64] = [:]
    private var currentTargets: [ActorSeen] = []
    private var currentEverybody: [ActorSeen] = []
    private var currentDesktops: [String] = []
    private var currentTierID: String = "dormant"
    private var currentMaxEdgePx: Int = 0
    private var currentTargetFPS: Int = 0

    public var activeStreamCount: Int { activeStreams.count }

    public init(
        registry: ActorSurfaceProviderRegistry = .shared,
        desktops: AIDesktops? = nil,
        computers: OwnComputers? = nil,
        captureBackend: any ActorSurfaceCaptureBackend = ScreenCaptureKitSurfaceBackend.shared
    ) {
        self.registry = registry
        self.desktops = desktops ?? .shared
        self.computers = computers ?? OwnComputers([])
        self.captureBackend = captureBackend
        self.screenRecordingGranted = captureBackend.hasScreenRecordingAccess
    }

    // MARK: What is shown

    /// Says which desktops and which AIs' windows somebody looks at now, how big, and how often. `everybody` is whoever else is here.
    /// `tierID == "dormant"`, or nothing to show, stops every capture at once.
    public func setActiveTargets(
        _ actors: [ActorSeen],
        among everybody: [ActorSeen] = [],
        desktops desktopIDs: [String] = [],
        tierID: String = "live",
        maxEdgePx: Int = 720,
        targetFPS: Int = 15
    ) {
        let tier = registry.demandTier(id: tierID)
        let tierEnabled = tier?.captureEnabled ?? (tierID != "dormant")
        let tierMaxFPS = tier.map { $0.maxFPS > 0 ? min(targetFPS, $0.maxFPS) : 0 } ?? targetFPS
        let tierMaxEdge = tier.map { $0.maxEdgePx > 0 ? min(maxEdgePx, $0.maxEdgePx) : maxEdgePx } ?? maxEdgePx

        let shown = Set(actors.map(\.id) + desktopIDs)
        guard tierEnabled, !shown.isEmpty, tierMaxFPS > 0 else {
            stopAllStreams()
            return
        }
        (currentTargets, currentEverybody) = (actors, everybody)
        currentDesktops = desktopIDs
        currentTierID = tierID
        currentMaxEdgePx = max(120, tierMaxEdge)
        currentTargetFPS = tierMaxFPS
        for id in Array(captureIDs.keys) where !shown.contains(id) { stopStream(for: id) }

        reconcileTask?.cancel()
        reconcileTask = Task { @MainActor [weak self] in await self?.reconcile() }
    }

    /// Stops every capture at once, and asks no computer any more. The desktops stay, and so does the last picture of each.
    public func stopAll() {
        stopAllStreams()
        computers.look(.nobody)
    }

    /// For when the app quits: every capture stops and every desktop closes.
    public func shutdown() {
        stopAll()
        attachments.removeAll()
        desktops.closeAll()
    }

    /// Shows this window for an AI, without bringing it to the front.
    @discardableResult
    public func attachWindow(_ candidate: ActorSurfaceWindowCandidate, for actor: ActorSeen) -> ActorSurfaceAttachment {
        let attachment = ActorSurfaceAttachment(
            actorID: actor.id, providerID: "desktop_independent_window", windowID: candidate.windowID,
            label: Self.label(candidate), isolatesUserDesktop: false
        )
        attachments[actor.id] = attachment
        reconcileCurrentTargetsIfActive()
        return attachment
    }

    /// Goes back to the window xDive finds for this AI by itself.
    public func detachSurface(for actorID: String) {
        attachments.removeValue(forKey: actorID)
        stopStream(for: actorID)
        frames.removeValue(forKey: actorID)
        reconcileCurrentTargetsIfActive()
    }

    /// The open windows a person can choose from, without xDive's own.
    public func refreshAvailableWindows() async {
        screenRecordingGranted = captureBackend.hasScreenRecordingAccess
        guard screenRecordingGranted else {
            availableWindows = []
            return
        }
        let all = await captureBackend.listWindowCandidates()
        availableWindows = ActorSurfaceWindowMatcher.eligibleCandidates(from: all)
    }

    /// What this AI's desktop, or its window, shows now, when a picture that new is already here. It captures nothing.
    public func latestSnapshot(for actorID: String, maxAgeSeconds: TimeInterval = 2.0) -> ActorGlanceSnapshot? {
        let desktop = desktops.desktop(ownedBy: actorID).flatMap { frames[$0.id] }
        guard let frame = desktop ?? frames[actorID],
              Date().timeIntervalSince(frame.capturedAt) <= maxAgeSeconds else {
            return nil
        }
        return frame.asGlanceSnapshot()
    }

    /// ONE canonical actor-screen truth shared by the Wall grid, `"Without a screen"`, hover popovers,
    /// and glance captures. An actor on this Mac owns a screen ONLY via an isolated virtual desktop or
    /// an explicit user-attached window — never by fuzzy-matching the user's front host desktop window.
    public func screenTruth(for actor: ActorSeen, isRoom: Bool = false) -> ActorScreenTruth {
        let remoteIDs = isRoom ? Set<String>() : computers.places(of: actor)
        let remoteComputers = remoteIDs.isEmpty
            ? []
            : computers.all.filter { remoteIDs.contains($0.id) && !$0.entry.isThisMac }

        // 1. Owned isolated virtual desktop on this Mac takes highest priority.
        if let desktop = desktops.desktop(ownedBy: actor.id) {
            let names = isRoom ? [] : ["this Mac"] + remoteComputers.map(\.entry.name)
            return ActorScreenTruth(
                source: .virtualDesktop(desktopID: desktop.id, displayID: desktop.displayID, name: desktop.name),
                computerNames: names,
                computerSymbol: "laptopcomputer"
            )
        }

        // 2. Explicit user-attached window (never auto-guessed host windows; skip if closed with no frame).
        if let attachment = attachments[actor.id],
           attachment.providerID == "desktop_independent_window",
           let windowID = attachment.windowID {
            let closedWithNoFrame: Bool = {
                if case .noAttachedSurface = feedStates[actor.id]?.status, frames[actor.id] == nil { return true }
                return false
            }()
            if !closedWithNoFrame {
                let names = isRoom ? [] : ["this Mac"] + remoteComputers.map(\.entry.name)
                return ActorScreenTruth(
                    source: .attachedWindow(windowID: windowID, label: attachment.label),
                    computerNames: names,
                    computerSymbol: "laptopcomputer"
                )
            }
        }

        // 3. Remote computer that has a screen (e.g. Mac 2, Studio Mac).
        if let remote = remoteComputers.first(where: \.entry.hasScreen) {
            let names = isRoom ? [] : remoteComputers.map(\.entry.name)
            return ActorScreenTruth(
                source: .remoteComputer(computerID: remote.id, computerName: remote.entry.name),
                computerNames: names,
                computerSymbol: "desktopcomputer"
            )
        }

        // 4. No own screen ("Without a screen"), while still reporting which computer(s) the actor is on.
        let names = isRoom ? [] : (remoteComputers.isEmpty ? ["this Mac"] : remoteComputers.map(\.entry.name))
        let symbol = remoteComputers.isEmpty ? "laptopcomputer" : "server.rack"
        return ActorScreenTruth(source: .none, computerNames: names, computerSymbol: symbol)
    }

    // MARK: Keeping the captures right

    private func reconcileCurrentTargetsIfActive() {
        guard currentTierID != "dormant", currentTargetFPS > 0 else { return }
        setActiveTargets(currentTargets, among: currentEverybody, desktops: currentDesktops, tierID: currentTierID, maxEdgePx: currentMaxEdgePx, targetFPS: currentTargetFPS)
    }

    private func stopAllStreams() {
        captureIDs.removeAll()
        (currentTargets, currentEverybody) = ([], [])
        currentDesktops = []
        currentTierID = "dormant"
        currentMaxEdgePx = 0
        currentTargetFPS = 0
        reconcileTask?.cancel()
        reconcileTask = nil
        for id in Array(activeStreams.keys) { stopStream(for: id) }
        for (id, was) in feedStates {
            setState(id, was.providerID, .dormant, label: was.attachmentLabel, tierID: "dormant", lastFrameAt: was.lastFrameAt, frameCount: was.frameCount)
        }
    }

    private func stopStream(for id: String) {
        captureIDs.removeValue(forKey: id)
        activeStreams.removeValue(forKey: id)?.token.stop()
        frameTimestamps.removeValue(forKey: id)
    }

    private func setState(
        _ id: String, _ providerID: String, _ status: ActorSurfaceFeedState.Status, label: String? = nil,
        tierID: String? = nil, lastFrameAt: Date? = nil, frameCount: Int = 0
    ) {
        feedStates[id] = ActorSurfaceFeedState(
            actorID: id, providerID: providerID, tierID: tierID ?? currentTierID, status: status, attachmentLabel: label,
            isIsolatedDesktop: providerID == "virtual_display", lastFrameAt: lastFrameAt, frameCount: frameCount
        )
    }

    /// No picture, and why. An AI's desktop keeps its last picture; a window that is gone has none.
    private func noPicture(_ id: String, _ reason: String, keepsLast: Bool = false) {
        stopStream(for: id)
        if !keepsLast { frames.removeValue(forKey: id) }
        setState(id, registry.fallbackProviderID, .noAttachedSurface(reason: reason))
    }

    private static func label(_ window: ActorSurfaceWindowCandidate) -> String {
        let title = window.title.trimmingCharacters(in: .whitespacesAndNewlines)
        return title.isEmpty ? window.appName : "\(window.appName) · \(title)"
    }

    private func reconcile() async {
        let actors = currentTargets, desktopIDs = currentDesktops, edge = currentMaxEdgePx, fps = currentTargetFPS
        screenRecordingGranted = captureBackend.hasScreenRecordingAccess
        guard screenRecordingGranted else {
            for id in desktopIDs { noPicture(id, "Allow Screen Recording to see this", keepsLast: true) }
            for actor in actors { noPicture(actor.id, "Allow Screen Recording to see this") }
            return
        }

        for id in desktopIDs {
            guard !Task.isCancelled else { return }
            guard let desktop = desktops[id], let displayID = desktop.displayID else { continue }
            let key = ActiveStreamKey(displayID: displayID, windowID: nil, maxEdgePx: edge, maxFPS: fps)
            await run(id, key, provider: "virtual_display", label: desktop.name) { [captureBackend] onFrame, onEnded in
                await captureBackend.startDisplayStream(
                    actorID: id, displayID: displayID, label: desktop.name, maxEdgePx: edge, maxFPS: fps, onFrame: onFrame, onEnded: onEnded)
            }
        }

        guard !actors.isEmpty, !Task.isCancelled else { return }
        let candidates = await captureBackend.listWindowCandidates()
        guard !Task.isCancelled else { return }
        let windows = ActorSurfaceWindowMatcher.eligibleCandidates(from: candidates)
        availableWindows = windows
        // With a hundred AIs and as many windows this takes a moment, and nobody waits for it.
        let everybody = currentEverybody, chosen = attachments.compactMapValues(\.windowID)
        let matched = await Task.detached(priority: .userInitiated) {
            ActorSurfaceWindowMatcher.matchBatch(for: actors, among: everybody, in: windows, pinnedWindowIDs: chosen)
        }.value
        guard !Task.isCancelled else { return }

        for actor in actors {
            guard !Task.isCancelled else { return }
            let id = actor.id
            guard let window = matched[id] else {
                noPicture(id, attachments[id] == nil ? "No desktop yet" : "That window was closed")
                continue
            }
            let key = ActiveStreamKey(displayID: nil, windowID: window.windowID, maxEdgePx: edge, maxFPS: fps)
            await run(id, key, provider: "desktop_independent_window", label: Self.label(window)) { [captureBackend] onFrame, onEnded in
                await captureBackend.startWindowStream(
                    actorID: id, candidate: window, maxEdgePx: edge, maxFPS: fps, onFrame: onFrame, onEnded: onEnded)
            }
        }
    }

    /// Starts one capture, unless the same one runs already.
    private func run(
        _ id: String, _ key: ActiveStreamKey, provider: String, label: String,
        start: (@escaping @Sendable (ActorSurfaceFrame) -> Void, @escaping @Sendable (String) -> Void) async -> ActorSurfaceStreamToken?
    ) async {
        guard activeStreams[id]?.key != key else { return }
        stopStream(for: id)
        setState(id, provider, .waitingForFirstFrame, label: label)
        let isDesktop = key.displayID != nil
        nextCaptureID &+= 1
        let captureID = nextCaptureID
        captureIDs[id] = captureID
        let token = await start({ [weak self] frame in
            Task { @MainActor [weak self] in
                guard let self, captureIDs[id] == captureID else { return }
                handleIncomingFrame(frame)
            }
        }, { [weak self] reason in
            Task { @MainActor [weak self] in
                guard self?.captureIDs[id] == captureID, self?.activeStreams[id]?.key == key else { return }
                self?.noPicture(id, reason, keepsLast: isDesktop)
            }
        })
        guard !Task.isCancelled, captureIDs[id] == captureID else {
            if captureIDs[id] == captureID { captureIDs.removeValue(forKey: id) }
            token?.stop()
            return
        }
        guard let token else {
            captureIDs.removeValue(forKey: id)
            noPicture(id, isDesktop ? "This desktop can't be shown right now" : "This window can't be shown", keepsLast: isDesktop)
            return
        }
        activeStreams[id] = ActiveStreamEntry(key: key, token: token)
    }

    private func handleIncomingFrame(_ frame: ActorSurfaceFrame) {
        guard currentTierID != "dormant" else { return }
        // Never surface a flat blank/black capture (e.g. occluded Electron/Chromium window) as a live window tile.
        if frame.providerID == "desktop_independent_window",
           ActorSurfaceGlanceCapturer.isMostlyBlankOrBlack(frame.image) {
            if frames[frame.actorID] == nil {
                setState(frame.actorID, registry.fallbackProviderID, .noAttachedSurface(reason: "Window has no visible picture"))
            }
            return
        }
        let now = frame.capturedAt
        var history = frameTimestamps[frame.actorID] ?? []
        history.append(now)
        history.removeAll { $0 < now.addingTimeInterval(-2.0) }
        frameTimestamps[frame.actorID] = history
        let fps = history.count >= 2 ? min(60.0, Double(history.count - 1) / max(0.05, now.timeIntervalSince(history[0]))) : 1.0

        let label = desktops[frame.actorID]?.name ?? attachments[frame.actorID]?.label ?? frame.windowTitle ?? frame.appName
        frames[frame.actorID] = frame
        setState(frame.actorID, frame.providerID, .streaming(fps: fps, width: frame.width, height: frame.height), label: label,
                 lastFrameAt: now, frameCount: (feedStates[frame.actorID]?.frameCount ?? 0) + 1)
    }
}
