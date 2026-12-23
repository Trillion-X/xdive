import Foundation

/// Lifecycle events emitted while pairing this iPhone over local RemotePairing.
public enum DeviceHubPairingEvent: Sendable, Equatable {
    case started
    case listenerReady(port: UInt16)
    case code(String)
    case provisionalSaved(DeviceHubTargetRecord)
    case paired(DeviceHubTargetRecord)
    case cancelled
}

/// Errors surfaced by the zero-overlay DeviceHub phone-control driver.
public enum DeviceHubError: Error, LocalizedError, Equatable, Sendable {
    case unavailable
    case invalidABI(expected: UInt32, actual: UInt32)
    case invalidArgument(String)
    case discoveryTimedOut(String)
    case bonjourFailed(String)
    case nativeFailure(code: String, stage: String, message: String)
    case sessionClosed
    case sessionTimeout(String)
    case screenshotUnavailable
    case quickLaunchUnavailable
    case quickLaunchFailed(bundleID: String, status: Int32)
    case unknownElement(Int)
    case notAPhoneAction(String)

    public var errorDescription: String? {
        switch self {
        case .unavailable:
            "Zero-overlay DeviceHub phone control is only available on iOS builds linked with DeviceHubFFI."
        case .invalidABI(let expected, let actual):
            "Incompatible DeviceHubFFI ABI version (expected \(expected), got \(actual))."
        case .invalidArgument(let detail):
            detail
        case .discoveryTimedOut(let detail):
            detail
        case .bonjourFailed(let detail):
            detail
        case .nativeFailure(let code, let stage, let message):
            message.isEmpty ? "DeviceHub failed at \(stage) (\(code))." : message
        case .sessionClosed:
            "The direct tunnel phone-control session is closed."
        case .sessionTimeout(let detail):
            detail
        case .screenshotUnavailable:
            "Timed out waiting for a screen frame from the direct tunnel."
        case .quickLaunchUnavailable:
            "App launch service is not ready on this iPhone. Ensure Developer Mode and developer services are active."
        case .quickLaunchFailed(let bundleID, let status):
            "Could not launch \(bundleID) (status \(status)). Unlock the iPhone and verify the app is installed."
        case .unknownElement(let index):
            "No visible element #\(index) in the current observation."
        case .notAPhoneAction(let name):
            "Action '\(name)' is handled by the loop, not sent to the phone."
        }
    }
}

#if os(iOS) && canImport(DeviceHubFFI)
import Darwin
import DeviceHubFFI
import UIKit
import Vision

/// Zero-overlay iOS phone-control driver backed directly by `DeviceHubFFI` over `CellUseTunnelController`
/// (`10.7.1.1 <-> 10.7.0.1`), requiring no XCUITest, no runner process, and no automation overlay.
public final class DeviceHubPhoneDriver: PhoneControl, @unchecked Sendable {
    public static let isAvailable: Bool = true
    private static let pairableHostModel = "Mac17,7"
    private static let tunnelPeerIPv4: [UInt8] = [10, 7, 0, 1]

    private let stateLock = NSLock()
    private var remoteOwner: NativeSessionOwner?
    private var remoteEventTask: Task<Void, Never>?
    private var pairingOwner: NativeSessionOwner?
    private var pairingPublisher: DeviceHubBonjourPublisher?

    private var inputReady: Bool = false
    private var terminalError: Error?
    private var latestScreenshot: CachedScreenshot?
    private var latestPixelWidth: Int = 0
    private var latestPixelHeight: Int = 0
    private var displayScale: Double = 3.0
    private var screenshotSequence: UInt64 = 0
    private var readyWaiters: [UUID: CheckedContinuation<Void, Error>] = [:]
    private var frameWaiters: [UUID: (minSequence: UInt64, continuation: CheckedContinuation<CachedScreenshot, Error>)] = [:]

    public init() {}

    public var isConnected: Bool {
        stateLock.withLock {
            remoteOwner != nil && inputReady && terminalError == nil
        }
    }

    // MARK: - Pairing

    /// Starts a Pairable Host session on an ephemeral TCP port, advertises `_remotepairing-pairable-host._tcp.`
    /// via Bonjour once the listener binds, reports the 6-digit PIN, and persists provisional + committed
    /// peer records into `secretStore` with immediate persistence ACKs.
    public func startPairing(
        displayName: String = "Trillion",
        secretStore: PhoneSecretStore,
        onEvent: @escaping @Sendable (DeviceHubPairingEvent) -> Void
    ) async throws -> DeviceHubTargetRecord {
        try verifyABI()
        cancelPairing()

        let controller = secretStore.loadOrCreateDeviceHubControllerIdentity()
        let generationUUID = UUID()
        let generation = NativeGeneration(generationUUID)
        let (stream, continuation) = AsyncThrowingStream<CopiedNativeEvent, Error>.makeStream()
        let callbackBox = NativeCallbackBox(generation: generation, continuation: continuation)
        let owner = NativeSessionOwner(generation: generation, callbackBox: callbackBox)
        let publisher = await MainActor.run { DeviceHubBonjourPublisher() }

        stateLock.withLock {
            pairingOwner = owner
            pairingPublisher = publisher
        }

        defer {
            let activeOwner = stateLock.withLock { () -> NativeSessionOwner? in
                let current = pairingOwner
                if current === owner {
                    pairingOwner = nil
                    pairingPublisher = nil
                }
                return current
            }
            Task { @MainActor in
                publisher.stop()
            }
            if let activeOwner {
                Task.detached {
                    await activeOwner.teardown()
                }
            }
        }

        try await owner.createPairing(
            controller: controller,
            displayName: displayName,
            model: Self.pairableHostModel,
            requestedPort: 0
        )
        try await owner.start()

        return try await withTaskCancellationHandler {
            for try await event in stream {
                try Task.checkCancellation()
                switch event {
                case .started:
                    onEvent(.started)

                case .pairingListenerReady(let port):
                    let advertisement = try PairableHostAdvertisement(
                        identifier: controller.identifier,
                        alternateIRK: controller.alternateIRK,
                        displayName: displayName,
                        model: Self.pairableHostModel,
                        listenerPort: Int(port)
                    )
                    try await publisher.publish(advertisement)
                    onEvent(.listenerReady(port: port))

                case .pairingCode(let pin):
                    onEvent(.code(pin))

                case .pairRecordProvisional(let requestID, let peer):
                    let record = peer.targetRecord(completion: .provisional)
                    let saved = secretStore.saveDeviceHubTargetRecord(record)
                    try await owner.completePersistence(requestID: requestID, succeeded: saved)
                    if !saved {
                        throw DeviceHubError.nativeFailure(
                            code: "keychain_write_failed",
                            stage: "persistence",
                            message: "Failed to save provisional pairing record to Keychain."
                        )
                    }
                    onEvent(.provisionalSaved(record))

                case .pairRecordCommitted(let requestID, let peer):
                    let record = peer.targetRecord(completion: .committed)
                    let saved = secretStore.saveDeviceHubTargetRecord(record)
                    try await owner.completePersistence(requestID: requestID, succeeded: saved)
                    if !saved {
                        throw DeviceHubError.nativeFailure(
                            code: "keychain_write_failed",
                            stage: "persistence",
                            message: "Failed to save committed pairing record to Keychain."
                        )
                    }
                    onEvent(.paired(record))
                    await MainActor.run { publisher.stop() }
                    await owner.teardown()
                    return record

                case .failed(let error):
                    throw error

                case .cancelled:
                    onEvent(.cancelled)
                    throw CancellationError()

                case .completed, .phaseChanged, .authenticated, .rsdReady, .screenshot, .inputReady, .displayGeometry:
                    break
                }
            }
            throw DeviceHubError.sessionClosed
        } onCancel: { [weak self] in
            self?.cancelPairing()
        }
    }

    public func cancelPairing() {
        let (owner, publisher) = stateLock.withLock { () -> (NativeSessionOwner?, DeviceHubBonjourPublisher?) in
            let pair = (pairingOwner, pairingPublisher)
            pairingOwner = nil
            pairingPublisher = nil
            return pair
        }
        if let publisher {
            Task { @MainActor in
                publisher.stop()
            }
        }
        if let owner {
            Task.detached {
                await owner.teardown()
            }
        }
    }

    // MARK: - Zero-Overlay Control Session

    /// Connects the local packet tunnel (`10.7.1.1 <-> 10.7.0.1`), discovers the iPhone's advertised
    /// `_remotepairing._tcp.` port via Bonjour, rewrites the target endpoint to `10.7.0.1:<port>`,
    /// opens `DH_REMOTE_OPERATION_SCREENSHOT_PROBE`, and waits until both `DH_EVENT_INPUT_READY`
    /// and an initial PNG screenshot arrive.
    public func connect(
        target: DeviceHubTargetRecord,
        controller: DeviceHubControllerIdentity,
        tunnel: CellUseTunnelController,
        secretStore: PhoneSecretStore? = nil
    ) async throws {
        try verifyABI()
        guard target.isValid else {
            throw DeviceHubError.invalidArgument("Stored DeviceHub pairing record is incomplete. Re-pair in Setup.")
        }
        guard controller.isValid else {
            throw DeviceHubError.invalidArgument("Stored DeviceHub controller identity is invalid. Re-pair in Setup.")
        }

        await disconnect()

        let scale = await MainActor.run { Self.currentScreenScale() }
        try await tunnel.connect(
            configuration: .standard,
            displayName: "Trillion Phone Control"
        )

        let browser = await MainActor.run { DeviceHubBonjourBrowser() }
        let discovered = try await browser.discover(
            matchingPeerAlternateIRK: target.peerAlternateIRK,
            timeoutSeconds: 10
        )

        let generation = NativeGeneration(UUID())
        let (stream, continuation) = AsyncThrowingStream<CopiedNativeEvent, Error>.makeStream()
        let callbackBox = NativeCallbackBox(generation: generation, continuation: continuation)
        let owner = NativeSessionOwner(generation: generation, callbackBox: callbackBox)

        stateLock.withLock {
            remoteOwner = owner
            inputReady = false
            terminalError = nil
            latestScreenshot = nil
            latestPixelWidth = 0
            latestPixelHeight = 0
            displayScale = scale
            screenshotSequence = 0
        }

        do {
            try await owner.createRemoteScreenshotProbe(
                controller: controller,
                target: target,
                ipv4Bytes: Self.tunnelPeerIPv4,
                service: discovered
            )
            try await owner.start()

            let eventTask: Task<Void, Never> = Task.detached { [weak self] in
                await self?.consumeRemoteEvents(stream: stream, owner: owner, secretStore: secretStore)
            }
            stateLock.withLock {
                remoteEventTask = eventTask
            }

            try await waitUntilReady(timeoutSeconds: 15)
        } catch {
            await disconnect()
            throw error
        }
    }

    public func disconnect() async {
        let (owner, eventTask, pendingReady, pendingFrames) = stateLock.withLock {
            let activeOwner = remoteOwner
            let activeTask = remoteEventTask
            let rWaiters = Array(readyWaiters.values)
            let fWaiters = Array(frameWaiters.values.map(\.continuation))
            remoteOwner = nil
            remoteEventTask = nil
            inputReady = false
            terminalError = DeviceHubError.sessionClosed
            latestScreenshot = nil
            readyWaiters.removeAll()
            frameWaiters.removeAll()
            return (activeOwner, activeTask, rWaiters, fWaiters)
        }

        for waiter in pendingReady {
            waiter.resume(throwing: DeviceHubError.sessionClosed)
        }
        for waiter in pendingFrames {
            waiter.resume(throwing: DeviceHubError.sessionClosed)
        }
        eventTask?.cancel()
        if let owner {
            await owner.releaseAllInputBestEffort()
            await owner.teardown()
        }
    }

    // MARK: - PhoneControl

    public func observe(includeImage: Bool) async throws -> Observation {
        let snapshot = try await awaitFreshScreenshot(timeoutSeconds: 2.0)
        let scale = stateLock.withLock { displayScale > 0 ? displayScale : 3.0 }
        let logicalWidth = Double(snapshot.width) / scale
        let logicalHeight = Double(snapshot.height) / scale

        return try await Task.detached(priority: .userInitiated) {
            guard let uiImage = UIImage(data: snapshot.png) else {
                throw DeviceHubError.screenshotUnavailable
            }
            let jpeg = includeImage ? uiImage.jpegData(compressionQuality: 0.72) : nil
            let elements = Self.recognizeElements(
                from: uiImage,
                logicalWidth: logicalWidth,
                logicalHeight: logicalHeight
            )
            return Observation(
                jpeg: jpeg,
                width: logicalWidth,
                height: logicalHeight,
                elements: elements,
                appBundleID: "",
                keyboardVisible: false,
                capturedAt: snapshot.receivedAt
            )
        }.value
    }

    public func perform(_ action: Action, decidedFrom observation: Observation) async throws {
        switch action {
        case .open(let app):
            try await quickLaunch(appNameOrBundleID: app)

        case .home:
            let owner = try requireConnectedOwner()
            try await owner.sendHardwareButton(button: DH_HARDWARE_BUTTON_HOME, phase: DH_BUTTON_PHASE_TAP)

        case .tap, .tapPoint:
            let owner = try requireConnectedOwner()
            let point = try resolveTapPoint(for: action, in: observation)
            let normalized = normalizePoint(x: point.x, y: point.y, observation: observation)
            try await owner.sendTouch(phase: DH_TOUCH_PHASE_TAP, x: normalized.x, y: normalized.y)

        case .swipe(let direction):
            let owner = try requireConnectedOwner()
            try await performSwipe(direction, on: owner)

        case .type(let text):
            let owner = try requireConnectedOwner()
            for character in text {
                try Task.checkCancellation()
                guard let stroke = DeviceHubHIDKeyboard.keystroke(for: character) else { continue }
                try await owner.sendKeyboard(
                    phase: DH_KEYBOARD_PHASE_TAP,
                    usage: stroke.usage,
                    modifiers: stroke.modifiers
                )
                try await Task.sleep(nanoseconds: 18_000_000)
            }

        case .enter:
            let owner = try requireConnectedOwner()
            try await owner.sendKeyboard(
                phase: DH_KEYBOARD_PHASE_TAP,
                usage: DeviceHubHIDKeyboard.returnUsage,
                modifiers: 0
            )

        case .wait(let seconds):
            guard seconds > 0 else { return }
            let clamped = min(seconds, 86_400)
            try await Task.sleep(nanoseconds: UInt64(clamped * 1_000_000_000))

        case .confirm:
            throw DeviceHubError.notAPhoneAction("confirm")
        case .say:
            throw DeviceHubError.notAPhoneAction("say")
        case .done:
            throw DeviceHubError.notAPhoneAction("done")
        }
    }

    public func perform(taps: [Action], decidedFrom observation: Observation) async throws {
        let owner = try requireConnectedOwner()
        let resolvedPoints = try taps.map { try resolveTapPoint(for: $0, in: observation) }
        for (idx, point) in resolvedPoints.enumerated() {
            try Task.checkCancellation()
            let normalized = normalizePoint(x: point.x, y: point.y, observation: observation)
            try await owner.sendTouch(phase: DH_TOUCH_PHASE_TAP, x: normalized.x, y: normalized.y)
            if idx + 1 < resolvedPoints.count {
                try await Task.sleep(nanoseconds: 40_000_000)
            }
        }
    }

    /// Sends a single HID Backspace tap (`0x2A`) over the active direct tunnel.
    public func sendBackspace() async throws {
        let owner = try requireConnectedOwner()
        try await owner.sendKeyboard(
            phase: DH_KEYBOARD_PHASE_TAP,
            usage: DeviceHubHIDKeyboard.backspaceUsage,
            modifiers: 0
        )
    }

    // MARK: - Private Remote Event Handling

    private func consumeRemoteEvents(
        stream: AsyncThrowingStream<CopiedNativeEvent, Error>,
        owner: NativeSessionOwner,
        secretStore: PhoneSecretStore?
    ) async {
        do {
            for try await event in stream {
                switch event {
                case .inputReady:
                    let waiters = stateLock.withLock { () -> [CheckedContinuation<Void, Error>] in
                        guard remoteOwner === owner else { return [] }
                        inputReady = true
                        guard latestScreenshot != nil else { return [] }
                        let list = Array(readyWaiters.values)
                        readyWaiters.removeAll()
                        return list
                    }
                    for waiter in waiters { waiter.resume() }

                case .screenshot(let data, let width, let height):
                    let (rWaiters, fWaiters, shot) = stateLock.withLock {
                        () -> ([CheckedContinuation<Void, Error>], [CheckedContinuation<CachedScreenshot, Error>], CachedScreenshot?) in
                        guard remoteOwner === owner else { return ([], [], nil) }
                        screenshotSequence &+= 1
                        let cached = CachedScreenshot(
                            png: data,
                            width: width,
                            height: height,
                            receivedAt: Date(),
                            sequence: screenshotSequence
                        )
                        latestScreenshot = cached
                        latestPixelWidth = width
                        latestPixelHeight = height

                        var readyToResume: [CheckedContinuation<Void, Error>] = []
                        if inputReady {
                            readyToResume = Array(readyWaiters.values)
                            readyWaiters.removeAll()
                        }

                        var framesToResume: [CheckedContinuation<CachedScreenshot, Error>] = []
                        var remaining: [UUID: (minSequence: UInt64, continuation: CheckedContinuation<CachedScreenshot, Error>)] = [:]
                        for (id, entry) in frameWaiters {
                            if cached.sequence >= entry.minSequence {
                                framesToResume.append(entry.continuation)
                            } else {
                                remaining[id] = entry
                            }
                        }
                        frameWaiters = remaining
                        return (readyToResume, framesToResume, cached)
                    }
                    for waiter in rWaiters { waiter.resume() }
                    if let shot {
                        for waiter in fWaiters { waiter.resume(returning: shot) }
                    }

                case .displayGeometry(let width, let height):
                    stateLock.withLock {
                        guard remoteOwner === owner else { return }
                        if width > 0, height > 0 {
                            latestPixelWidth = width
                            latestPixelHeight = height
                        }
                    }

                case .pairRecordCommitted(let requestID, let peer):
                    let record = peer.targetRecord(completion: .committed)
                    let saved = secretStore?.saveDeviceHubTargetRecord(record) ?? true
                    try? await owner.completePersistence(requestID: requestID, succeeded: saved)

                case .failed(let error):
                    failAllWaiters(owner: owner, error: error)
                    return

                case .cancelled, .completed:
                    failAllWaiters(owner: owner, error: DeviceHubError.sessionClosed)
                    return

                case .started, .phaseChanged, .pairingListenerReady, .pairingCode,
                     .pairRecordProvisional, .authenticated, .rsdReady:
                    break
                }
            }
            failAllWaiters(owner: owner, error: DeviceHubError.sessionClosed)
        } catch {
            failAllWaiters(owner: owner, error: error)
        }
    }

    private func failAllWaiters(owner: NativeSessionOwner, error: Error) {
        let (rWaiters, fWaiters) = stateLock.withLock {
            () -> ([CheckedContinuation<Void, Error>], [CheckedContinuation<CachedScreenshot, Error>]) in
            guard remoteOwner === owner else { return ([], []) }
            terminalError = error
            let r = Array(readyWaiters.values)
            let f = Array(frameWaiters.values.map(\.continuation))
            readyWaiters.removeAll()
            frameWaiters.removeAll()
            return (r, f)
        }
        for waiter in rWaiters { waiter.resume(throwing: error) }
        for waiter in fWaiters { waiter.resume(throwing: error) }
    }

    private func waitUntilReady(timeoutSeconds: TimeInterval) async throws {
        let waiterID = UUID()
        let timeoutTask = Task.detached { [weak self] in
            let nanos = UInt64(max(1, timeoutSeconds) * 1_000_000_000)
            try? await Task.sleep(nanoseconds: nanos)
            guard !Task.isCancelled, let self else { return }
            let waiter = self.stateLock.withLock { self.readyWaiters.removeValue(forKey: waiterID) }
            waiter?.resume(throwing: DeviceHubError.sessionTimeout(
                "Timed out waiting for direct tunnel input and first screen frame. Unlock the iPhone and verify Developer Mode."
            ))
        }
        defer { timeoutTask.cancel() }

        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                let immediate: Result<Void, Error>? = stateLock.withLock {
                    if let error = terminalError {
                        return .failure(error)
                    }
                    if inputReady && latestScreenshot != nil {
                        return .success(())
                    }
                    readyWaiters[waiterID] = continuation
                    return nil
                }
                if let immediate {
                    continuation.resume(with: immediate)
                }
            }
        } onCancel: { [weak self] in
            guard let self else { return }
            let waiter = self.stateLock.withLock { self.readyWaiters.removeValue(forKey: waiterID) }
            waiter?.resume(throwing: CancellationError())
        }
    }

    private func awaitFreshScreenshot(timeoutSeconds: TimeInterval) async throws -> CachedScreenshot {
        let (targetSeq, existing, failure) = stateLock.withLock {
            (screenshotSequence &+ 1, latestScreenshot, terminalError)
        }
        if let failure { throw failure }
        _ = try requireConnectedOwner()

        let waiterID = UUID()
        let timeoutTask = Task.detached { [weak self] in
            let nanos = UInt64(max(0.2, timeoutSeconds) * 1_000_000_000)
            try? await Task.sleep(nanoseconds: nanos)
            guard !Task.isCancelled, let self else { return }
            let entry = self.stateLock.withLock { self.frameWaiters.removeValue(forKey: waiterID) }
            if let entry {
                let fallback = self.stateLock.withLock { self.latestScreenshot }
                if let fallback, Date().timeIntervalSince(fallback.receivedAt) < 5.0 {
                    entry.continuation.resume(returning: fallback)
                } else {
                    entry.continuation.resume(throwing: DeviceHubError.screenshotUnavailable)
                }
            }
        }
        defer { timeoutTask.cancel() }

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let immediate: Result<CachedScreenshot, Error>? = stateLock.withLock {
                    if let error = terminalError {
                        return .failure(error)
                    }
                    if let current = latestScreenshot, current.sequence >= targetSeq {
                        return .success(current)
                    }
                    frameWaiters[waiterID] = (targetSeq, continuation)
                    return nil
                }
                if let immediate {
                    continuation.resume(with: immediate)
                } else if existing == nil {
                    // Nothing cached yet; waiter remains registered until first frame or timeout.
                }
            }
        } onCancel: { [weak self] in
            guard let self else { return }
            let entry = self.stateLock.withLock { self.frameWaiters.removeValue(forKey: waiterID) }
            entry?.continuation.resume(throwing: CancellationError())
        }
    }

    // MARK: - Quick Launch, Gestures, Normalization & Vision OCR

    private func quickLaunch(appNameOrBundleID: String) async throws {
        _ = try requireConnectedOwner()
        let bundleID = DeviceHubKnownApps.resolve(appNameOrBundleID)
        guard !bundleID.isEmpty else {
            throw DeviceHubError.invalidArgument("App name is empty.")
        }

        // Wait briefly if quick-launch worker is still registering right after connect.
        if !dh_quick_launch_available() {
            for _ in 0 ..< 8 {
                try await Task.sleep(nanoseconds: 60_000_000)
                if dh_quick_launch_available() { break }
            }
        }
        guard dh_quick_launch_available() else {
            throw DeviceHubError.quickLaunchUnavailable
        }

        let launchID = bundleID.withCString { cString in
            dh_quick_launch_bundle(cString)
        }
        guard launchID > 0 else {
            throw DeviceHubError.quickLaunchFailed(bundleID: bundleID, status: 0)
        }

        defer {
            _ = dh_quick_launch_poll(launchID, true)
        }

        let deadline = Date().addingTimeInterval(3.2)
        while Date() < deadline {
            try Task.checkCancellation()
            let status = dh_quick_launch_poll(launchID, false)
            if status == 1 {
                return
            }
            if status < 0 {
                throw DeviceHubError.quickLaunchFailed(bundleID: bundleID, status: status)
            }
            try await Task.sleep(nanoseconds: 60_000_000)
        }
        throw DeviceHubError.quickLaunchFailed(bundleID: bundleID, status: -4)
    }

    private func performSwipe(_ direction: SwipeDirection, on owner: NativeSessionOwner) async throws {
        let (startX, startY, endX, endY): (Double, Double, Double, Double) = switch direction {
        case .up:
            (0.50, 0.72, 0.50, 0.25)
        case .down:
            (0.50, 0.25, 0.50, 0.72)
        case .left:
            (0.82, 0.50, 0.18, 0.50)
        case .right:
            (0.18, 0.50, 0.82, 0.50)
        }

        let start = normalizedUnitPoint(ux: startX, uy: startY)
        try await owner.sendTouch(phase: DH_TOUCH_PHASE_DOWN, x: start.x, y: start.y)

        let steps = 8
        for step in 1 ... steps {
            try Task.checkCancellation()
            try await Task.sleep(nanoseconds: 15_000_000)
            let t = Double(step) / Double(steps)
            let ux = startX + (endX - startX) * t
            let uy = startY + (endY - startY) * t
            let pt = normalizedUnitPoint(ux: ux, uy: uy)
            try await owner.sendTouch(phase: DH_TOUCH_PHASE_MOVE, x: pt.x, y: pt.y)
        }

        let end = normalizedUnitPoint(ux: endX, uy: endY)
        try await owner.sendTouch(phase: DH_TOUCH_PHASE_UP, x: end.x, y: end.y)
    }

    private func resolveTapPoint(for action: Action, in observation: Observation) throws -> (x: Double, y: Double) {
        switch action {
        case .tap(let index):
            guard let element = observation.element(index) else {
                throw DeviceHubError.unknownElement(index)
            }
            return (element.centerX, element.centerY)
        case .tapPoint(let x, let y):
            return (x, y)
        default:
            throw DeviceHubError.notAPhoneAction("\(action)")
        }
    }

    private func normalizePoint(x: Double, y: Double, observation: Observation) -> (x: UInt16, y: UInt16) {
        let (pixelW, pixelH, scale) = stateLock.withLock {
            (latestPixelWidth, latestPixelHeight, displayScale > 0 ? displayScale : 3.0)
        }
        let maxPixelX = Double(max(pixelW - 1, 1))
        let maxPixelY = Double(max(pixelH - 1, 1))

        let pixelX: Double
        let pixelY: Double
        if observation.width > 0, observation.height > 0, pixelW > 1, pixelH > 1 {
            pixelX = (x / observation.width) * maxPixelX
            pixelY = (y / observation.height) * maxPixelY
        } else {
            pixelX = x * scale
            pixelY = y * scale
        }

        let clampedX = min(max(pixelX, 0), maxPixelX)
        let clampedY = min(max(pixelY, 0), maxPixelY)
        let nx = UInt16(((clampedX / maxPixelX) * Double(UInt16.max)).rounded(.towardZero))
        let ny = UInt16(((clampedY / maxPixelY) * Double(UInt16.max)).rounded(.towardZero))
        return (nx, ny)
    }

    private func normalizedUnitPoint(ux: Double, uy: Double) -> (x: UInt16, y: UInt16) {
        let cx = min(max(ux, 0), 1)
        let cy = min(max(uy, 0), 1)
        return (
            UInt16((cx * Double(UInt16.max)).rounded(.towardZero)),
            UInt16((cy * Double(UInt16.max)).rounded(.towardZero))
        )
    }

    private static func recognizeElements(
        from image: UIImage,
        logicalWidth: Double,
        logicalHeight: Double
    ) -> [ScreenElement] {
        guard let cgImage = image.cgImage, logicalWidth > 0, logicalHeight > 0 else {
            return []
        }

        var rawItems: [(label: String, x: Double, y: Double, width: Double, height: Double)] = []
        let request = VNRecognizeTextRequest { req, _ in
            guard let observations = req.results as? [VNRecognizedTextObservation] else { return }
            for item in observations {
                guard let candidate = item.topCandidates(1).first else { continue }
                let text = candidate.string.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !text.isEmpty else { continue }
                let box = item.boundingBox
                let x = max(0, box.origin.x * logicalWidth)
                let y = max(0, (1.0 - box.origin.y - box.size.height) * logicalHeight)
                let width = max(1, box.size.width * logicalWidth)
                let height = max(1, box.size.height * logicalHeight)
                rawItems.append((text, x, y, width, height))
            }
        }
        request.recognitionLevel = .fast
        request.usesLanguageCorrection = false

        let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
        try? handler.perform([request])

        rawItems.sort { lhs, rhs in
            if abs(lhs.y - rhs.y) > 12 {
                return lhs.y < rhs.y
            }
            return lhs.x < rhs.x
        }

        return rawItems.enumerated().map { offset, item in
            ScreenElement(
                index: offset + 1,
                kind: "Text",
                label: item.label,
                identifier: "",
                x: item.x,
                y: item.y,
                width: item.width,
                height: item.height
            )
        }
    }

    private func requireConnectedOwner() throws -> NativeSessionOwner {
        try stateLock.withLock {
            if let error = terminalError {
                throw error
            }
            guard let owner = remoteOwner, inputReady else {
                throw DeviceHubError.sessionClosed
            }
            return owner
        }
    }

    private func verifyABI() throws {
        let actual = dh_ffi_abi_version()
        guard actual == DH_ABI_VERSION else {
            throw DeviceHubError.invalidABI(expected: DH_ABI_VERSION, actual: actual)
        }
    }

    @MainActor
    private static func currentScreenScale() -> Double {
        for scene in UIApplication.shared.connectedScenes {
            if let windowScene = scene as? UIWindowScene {
                let scale = windowScene.screen.scale
                if scale > 0 { return Double(scale) }
            }
        }
        let fallback = UIScreen.main.scale
        return fallback > 0 ? Double(fallback) : 3.0
    }
}

// MARK: - Private Native C-ABI Ownership & Marshalling

private struct CachedScreenshot: Sendable {
    let png: Data
    let width: Int
    let height: Int
    let receivedAt: Date
    let sequence: UInt64
}

private struct NativeGeneration: Equatable, Sendable {
    let high: UInt64
    let low: UInt64

    init(_ uuid: UUID) {
        var raw = uuid.uuid
        let bytes = withUnsafeBytes(of: &raw) { Array($0) }
        self.high = bytes.prefix(8).reduce(UInt64.zero) { ($0 << 8) | UInt64($1) }
        self.low = bytes.suffix(8).reduce(UInt64.zero) { ($0 << 8) | UInt64($1) }
    }

    var dhValue: DhGeneration {
        DhGeneration(high: high, low: low)
    }
}

private struct CopiedVerifiedPeer: Sendable {
    let deviceID: String
    let accountIdentifier: String
    let peerIdentifier: String
    let peerPublicKey: Data
    let peerAlternateIRK: Data
    let displayName: String
    let productType: String

    func targetRecord(completion: DeviceHubPairingCompletion) -> DeviceHubTargetRecord {
        DeviceHubTargetRecord(
            deviceID: deviceID,
            accountIdentifier: accountIdentifier,
            peerIdentifier: peerIdentifier,
            peerPublicKey: peerPublicKey,
            peerAlternateIRK: peerAlternateIRK,
            displayName: displayName,
            productType: productType,
            completion: completion
        )
    }
}

private enum CopiedNativeEvent: Sendable {
    case started
    case phaseChanged(UInt32)
    case pairingListenerReady(port: UInt16)
    case pairingCode(String)
    case pairRecordProvisional(requestID: UInt64, peer: CopiedVerifiedPeer)
    case pairRecordCommitted(requestID: UInt64, peer: CopiedVerifiedPeer)
    case authenticated
    case rsdReady
    case screenshot(png: Data, width: Int, height: Int)
    case inputReady
    case displayGeometry(width: Int, height: Int)
    case completed
    case cancelled
    case failed(DeviceHubError)
}

/// Closure-scoped heap arena for borrowed `DhBytes` pointers passed to synchronous C constructors.
/// Explicitly zeroizes all buffers before freeing.
private final class NativeInputArena {
    private struct Allocation {
        let byteCount: Int
        let pointer: UnsafeMutableRawPointer
    }

    private var allocations: [Allocation] = []

    deinit {
        for allocation in allocations {
            _ = memset_s(allocation.pointer, allocation.byteCount, 0, allocation.byteCount)
            allocation.pointer.deallocate()
        }
    }

    func bytes(_ data: Data) -> DhBytes {
        guard !data.isEmpty else {
            return DhBytes(data: nil, count: 0)
        }
        let pointer = UnsafeMutableRawPointer.allocate(
            byteCount: data.count,
            alignment: MemoryLayout<UInt8>.alignment
        )
        data.copyBytes(to: UnsafeMutableRawBufferPointer(start: pointer, count: data.count))
        allocations.append(Allocation(byteCount: data.count, pointer: pointer))
        return DhBytes(
            data: UnsafePointer(pointer.assumingMemoryBound(to: UInt8.self)),
            count: data.count
        )
    }

    func bytes(_ text: String) -> DhBytes {
        bytes(Data(text.utf8))
    }
}

/// Callback receiver retained across the lifetime of one `DhSession` and released only after `dh_session_free`.
private final class NativeCallbackBox: @unchecked Sendable {
    private let lock = NSLock()
    private let generation: NativeGeneration
    private let continuation: AsyncThrowingStream<CopiedNativeEvent, Error>.Continuation
    private var isClosed = false

    init(
        generation: NativeGeneration,
        continuation: AsyncThrowingStream<CopiedNativeEvent, Error>.Continuation
    ) {
        self.generation = generation
        self.continuation = continuation
    }

    func beginClosing() {
        lock.withLock {
            isClosed = true
        }
    }

    func finishAfterTeardown() {
        lock.withLock {
            isClosed = true
        }
        continuation.finish()
    }

    /// Synchronously copies all borrowed `DhEvent` spans before returning to Rust.
    /// Never calls `dh_session_cancel` or `dh_session_free`.
    func handleControlEvent(_ pointer: UnsafePointer<DhEvent>?) {
        guard let pointer else { return }
        let native = pointer.pointee
        guard native.struct_size == UInt32(MemoryLayout<DhEvent>.size),
              native.abi_version == DH_ABI_VERSION,
              native.generation.high == generation.high,
              native.generation.low == generation.low else {
            return
        }

        let shouldDrop = lock.withLock { isClosed }
        guard !shouldDrop else { return }

        guard let copied = copyEvent(native) else { return }

        let terminal: Bool
        switch copied {
        case .completed, .cancelled, .failed:
            terminal = true
        default:
            terminal = false
        }

        let shouldEmit = lock.withLock { () -> Bool in
            guard !isClosed else { return false }
            if terminal {
                isClosed = true
            }
            return true
        }
        guard shouldEmit else { return }

        _ = continuation.yield(copied)
        if terminal {
            continuation.finish()
        }
    }

    private func copyEvent(_ event: DhEvent) -> CopiedNativeEvent? {
        switch event.kind {
        case DH_EVENT_SESSION_STARTED:
            return .started

        case DH_EVENT_PHASE_CHANGED:
            return .phaseChanged(event.phase)

        case DH_EVENT_PAIRING_LISTENER_READY:
            guard event.value > 0, event.value <= UInt64(UInt16.max) else { return nil }
            return .pairingListenerReady(port: UInt16(event.value))

        case DH_EVENT_PAIRING_CODE:
            guard let pin = copyUTF8(event.payload), !pin.isEmpty else { return nil }
            return .pairingCode(pin)

        case DH_EVENT_PAIR_RECORD_PROVISIONAL:
            guard event.request_id > 0, let peer = copyPeer(event.peer) else { return nil }
            return .pairRecordProvisional(requestID: event.request_id, peer: peer)

        case DH_EVENT_PAIR_RECORD_COMMITTED:
            guard event.request_id > 0, let peer = copyPeer(event.peer) else { return nil }
            return .pairRecordCommitted(requestID: event.request_id, peer: peer)

        case DH_EVENT_AUTHENTICATED:
            return .authenticated

        case DH_EVENT_RSD_READY:
            return .rsdReady

        case DH_EVENT_SCREENSHOT_PNG:
            guard event.image_width > 0, event.image_height > 0,
                  let png = copyBytes(event.payload), !png.isEmpty else {
                return nil
            }
            return .screenshot(
                png: png,
                width: Int(event.image_width),
                height: Int(event.image_height)
            )

        case DH_EVENT_INPUT_READY:
            return .inputReady

        case DH_EVENT_DISPLAY_GEOMETRY:
            guard let geomPtr = event.display_geometry else { return nil }
            let geom = geomPtr.pointee
            return .displayGeometry(width: Int(geom.pixel_width), height: Int(geom.pixel_height))

        case DH_EVENT_SESSION_COMPLETED:
            return .completed

        case DH_EVENT_SESSION_CANCELLED:
            return .cancelled

        case DH_EVENT_SESSION_FAILED:
            let payloadData = copyBytes(event.payload) ?? Data()
            return .failed(Self.decodeErrorJSON(payloadData))

        default:
            return nil
        }
    }

    private func copyPeer(_ pointer: UnsafePointer<DhVerifiedPeer>?) -> CopiedVerifiedPeer? {
        guard let pointer else { return nil }
        let peer = pointer.pointee
        guard
            let deviceID = copyUTF8(peer.device_id),
            let accountID = copyUTF8(peer.account_identifier),
            let peerID = copyUTF8(peer.peer_identifier),
            let publicKey = copyBytes(peer.peer_public_key),
            let alternateIRK = copyBytes(peer.peer_alternate_irk),
            let displayName = copyUTF8(peer.display_name),
            let productType = copyUTF8(peer.product_type)
        else {
            return nil
        }
        return CopiedVerifiedPeer(
            deviceID: deviceID,
            accountIdentifier: accountID,
            peerIdentifier: peerID,
            peerPublicKey: publicKey,
            peerAlternateIRK: alternateIRK,
            displayName: displayName,
            productType: productType
        )
    }

    private func copyBytes(_ span: DhBytes) -> Data? {
        guard span.count <= 64 * 1024 * 1024 else { return nil }
        guard span.count > 0 else { return Data() }
        guard let ptr = span.data else { return nil }
        return Data(bytes: ptr, count: span.count)
    }

    private func copyUTF8(_ span: DhBytes) -> String? {
        guard let data = copyBytes(span) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    static func decodeErrorJSON(_ data: Data) -> DeviceHubError {
        struct ErrorPayload: Decodable {
            let code: String
            let stage: String
            let message: String?
        }
        if !data.isEmpty, let decoded = try? JSONDecoder().decode(ErrorPayload.self, from: data) {
            return .nativeFailure(
                code: decoded.code,
                stage: decoded.stage,
                message: decoded.message ?? ""
            )
        }
        return .nativeFailure(code: "native_failure", stage: "native_boundary", message: "DeviceHub session error.")
    }
}

private let deviceHubControlCallback: DhEventCallback = { event, context in
    guard let context else { return }
    Unmanaged<NativeCallbackBox>
        .fromOpaque(context)
        .takeUnretainedValue()
        .handleControlEvent(event)
}

/// Serial owner of one `DhSession *` handle; all C calls are serialized on `queue`.
private final class NativeSessionOwner: @unchecked Sendable {
    private let queue: DispatchQueue
    private let generation: NativeGeneration
    private let callbackBox: NativeCallbackBox
    private var retainedBox: Unmanaged<NativeCallbackBox>?
    private var handle: OpaquePointer?
    private var isFreed = false

    init(generation: NativeGeneration, callbackBox: NativeCallbackBox) {
        self.generation = generation
        self.callbackBox = callbackBox
        self.retainedBox = Unmanaged.passRetained(callbackBox)
        self.queue = DispatchQueue(label: "ai.xdive.devicehub.session.\(generation.high)")
    }

    deinit {
        // Ensure callback box is never leaked if teardown was not explicitly awaited.
        if !isFreed, handle == nil {
            retainedBox?.release()
            retainedBox = nil
        }
    }

    func createPairing(
        controller: DeviceHubControllerIdentity,
        displayName: String,
        model: String,
        requestedPort: UInt16
    ) async throws {
        try await onQueue {
            guard !self.isFreed, self.handle == nil, let context = self.retainedBox?.toOpaque() else {
                throw DeviceHubError.sessionClosed
            }
            let arena = NativeInputArena()
            var nativeController = Self.makeControllerIdentity(controller, arena: arena)
            var config = DhPairingSessionConfig()
            config.struct_size = UInt32(MemoryLayout<DhPairingSessionConfig>.size)
            config.abi_version = DH_ABI_VERSION
            config.generation = self.generation.dhValue
            config.display_name = arena.bytes(displayName)
            config.model = arena.bytes(model)
            config.requested_port = requestedPort
            config.callback = deviceHubControlCallback
            config.callback_context = context

            var created: OpaquePointer?
            var err: OpaquePointer?
            let status = withUnsafePointer(to: &nativeController) { ctrlPtr in
                config.controller_identity = ctrlPtr
                return withUnsafePointer(to: &config) { cfgPtr in
                    dh_pairing_session_create(cfgPtr, &created, &err)
                }
            }
            if status != DH_STATUS_OK || created == nil {
                let failure = Self.consumeError(&err, fallbackCode: "pairing_create_failed")
                throw failure
            }
            self.handle = created
        }
    }

    func createRemoteScreenshotProbe(
        controller: DeviceHubControllerIdentity,
        target: DeviceHubTargetRecord,
        ipv4Bytes: [UInt8],
        service: DeviceHubDiscoveredService
    ) async throws {
        try await onQueue {
            guard !self.isFreed, self.handle == nil, let context = self.retainedBox?.toOpaque() else {
                throw DeviceHubError.sessionClosed
            }
            guard ipv4Bytes.count == 4 else {
                throw DeviceHubError.invalidArgument("Expected 4 IPv4 bytes for tunnel endpoint.")
            }
            let arena = NativeInputArena()
            var nativeController = Self.makeControllerIdentity(controller, arena: arena)
            var nativeTarget = Self.makeTargetRecord(target, arena: arena)
            var nativeService = Self.makeRemoteService(ipv4Bytes: ipv4Bytes, service: service, arena: arena)

            var config = DhRemoteSessionConfig()
            config.struct_size = UInt32(MemoryLayout<DhRemoteSessionConfig>.size)
            config.abi_version = DH_ABI_VERSION
            config.generation = self.generation.dhValue
            config.operation = DH_REMOTE_OPERATION_SCREENSHOT_PROBE
            config.reserved = 0
            config.video_negotiator_offer = DhBytes(data: nil, count: 0)
            config.callback = deviceHubControlCallback
            config.callback_context = context
            config.media_callback = nil
            config.media_callback_context = nil

            var created: OpaquePointer?
            var err: OpaquePointer?
            let status = withUnsafePointer(to: &nativeController) { ctrlPtr in
                config.controller_identity = ctrlPtr
                return withUnsafePointer(to: &nativeTarget) { targetPtr in
                    config.target = targetPtr
                    return withUnsafePointer(to: &nativeService) { svcPtr in
                        config.service = svcPtr
                        return withUnsafePointer(to: &config) { cfgPtr in
                            dh_remote_session_create(cfgPtr, &created, &err)
                        }
                    }
                }
            }
            if status != DH_STATUS_OK || created == nil {
                let failure = Self.consumeError(&err, fallbackCode: "remote_create_failed")
                throw failure
            }
            self.handle = created
        }
    }

    func start() async throws {
        try await onQueue {
            guard let handle = self.handle, !self.isFreed else {
                throw DeviceHubError.sessionClosed
            }
            var err: OpaquePointer?
            let status = dh_session_start(handle, &err)
            if status != DH_STATUS_OK {
                throw Self.consumeError(&err, fallbackCode: "session_start_failed")
            }
        }
    }

    func completePersistence(requestID: UInt64, succeeded: Bool) async throws {
        try await onQueue {
            guard let handle = self.handle, !self.isFreed else {
                throw DeviceHubError.sessionClosed
            }
            var err: OpaquePointer?
            let outcome: DhPersistenceOutcome = succeeded ? DH_PERSISTENCE_SUCCEEDED : DH_PERSISTENCE_FAILED
            let status = dh_session_complete_persistence(handle, requestID, outcome, &err)
            if status != DH_STATUS_OK {
                throw Self.consumeError(&err, fallbackCode: "persistence_ack_failed")
            }
        }
    }

    func sendTouch(phase: DhTouchPhase, x: UInt16, y: UInt16) async throws {
        try await onQueue {
            guard let handle = self.handle, !self.isFreed else {
                throw DeviceHubError.sessionClosed
            }
            var input = DhTouchInput()
            input.struct_size = UInt32(MemoryLayout<DhTouchInput>.size)
            input.abi_version = DH_ABI_VERSION
            input.generation = self.generation.dhValue
            input.phase = phase
            input.x = x
            input.y = y
            input.reserved = 0
            var err: OpaquePointer?
            let status = withUnsafePointer(to: &input) { ptr in
                dh_session_send_touch(handle, ptr, &err)
            }
            if status != DH_STATUS_OK {
                throw Self.consumeError(&err, fallbackCode: "touch_failed")
            }
        }
    }

    func sendKeyboard(phase: DhKeyboardPhase, usage: UInt16, modifiers: UInt8) async throws {
        try await onQueue {
            guard let handle = self.handle, !self.isFreed else {
                throw DeviceHubError.sessionClosed
            }
            var input = DhKeyboardInput()
            input.struct_size = UInt32(MemoryLayout<DhKeyboardInput>.size)
            input.abi_version = DH_ABI_VERSION
            input.generation = self.generation.dhValue
            input.phase = phase
            input.usage = usage
            input.modifiers = modifiers
            input.reserved = 0
            var err: OpaquePointer?
            let status = withUnsafePointer(to: &input) { ptr in
                dh_session_send_keyboard(handle, ptr, &err)
            }
            if status != DH_STATUS_OK {
                throw Self.consumeError(&err, fallbackCode: "keyboard_failed")
            }
        }
    }

    func sendHardwareButton(button: DhHardwareButton, phase: DhButtonPhase) async throws {
        try await onQueue {
            guard let handle = self.handle, !self.isFreed else {
                throw DeviceHubError.sessionClosed
            }
            var input = DhHardwareButtonInput()
            input.struct_size = UInt32(MemoryLayout<DhHardwareButtonInput>.size)
            input.abi_version = DH_ABI_VERSION
            input.generation = self.generation.dhValue
            input.button = button
            input.phase = phase
            input.reserved = 0
            var err: OpaquePointer?
            let status = withUnsafePointer(to: &input) { ptr in
                dh_session_send_hardware_button(handle, ptr, &err)
            }
            if status != DH_STATUS_OK {
                throw Self.consumeError(&err, fallbackCode: "button_failed")
            }
        }
    }

    func releaseAllInputBestEffort() async {
        try? await onQueue {
            guard let handle = self.handle, !self.isFreed else { return }
            var input = DhReleaseAllInput()
            input.struct_size = UInt32(MemoryLayout<DhReleaseAllInput>.size)
            input.abi_version = DH_ABI_VERSION
            input.generation = self.generation.dhValue
            var err: OpaquePointer?
            _ = withUnsafePointer(to: &input) { ptr in
                dh_session_release_all_input(handle, ptr, &err)
            }
            if err != nil {
                dh_error_free(&err)
            }
        }
    }

    func teardown() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            queue.async {
                if !self.isFreed {
                    self.callbackBox.beginClosing()
                    if let active = self.handle {
                        var err: OpaquePointer?
                        _ = dh_session_cancel(active, &err)
                        if err != nil {
                            dh_error_free(&err)
                        }
                        _ = dh_session_free(&self.handle)
                    }
                    self.isFreed = true
                    self.callbackBox.finishAfterTeardown()
                    self.retainedBox?.release()
                    self.retainedBox = nil
                }
                continuation.resume()
            }
        }
    }

    private func onQueue(_ work: @escaping () throws -> Void) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            queue.async {
                do {
                    try work()
                    continuation.resume()
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    private static func makeControllerIdentity(
        _ controller: DeviceHubControllerIdentity,
        arena: NativeInputArena
    ) -> DhControllerIdentity {
        var value = DhControllerIdentity()
        value.struct_size = UInt32(MemoryLayout<DhControllerIdentity>.size)
        value.abi_version = DH_ABI_VERSION
        value.identifier = arena.bytes(controller.identifier.uuidString)
        value.udid = arena.bytes(controller.udid)
        value.long_term_secret_key = arena.bytes(controller.longTermSecretKey)
        value.alternate_irk = arena.bytes(controller.alternateIRK)
        return value
    }

    private static func makeTargetRecord(
        _ target: DeviceHubTargetRecord,
        arena: NativeInputArena
    ) -> DhTargetPairingRecord {
        var value = DhTargetPairingRecord()
        value.struct_size = UInt32(MemoryLayout<DhTargetPairingRecord>.size)
        value.abi_version = DH_ABI_VERSION
        value.device_id = arena.bytes(target.deviceID)
        value.account_identifier = arena.bytes(target.accountIdentifier)
        value.peer_identifier = arena.bytes(target.peerIdentifier)
        value.peer_public_key = arena.bytes(target.peerPublicKey)
        value.peer_alternate_irk = arena.bytes(target.peerAlternateIRK)
        value.display_name = arena.bytes(target.displayName)
        value.product_type = arena.bytes(target.productType)
        value.completion = target.completion == .committed
            ? DH_PAIRING_COMPLETION_COMMITTED
            : DH_PAIRING_COMPLETION_PROVISIONAL
        value.reserved = 0
        return value
    }

    private static func makeRemoteService(
        ipv4Bytes: [UInt8],
        service: DeviceHubDiscoveredService,
        arena: NativeInputArena
    ) -> DhValidatedRemoteService {
        var endpoint = DhResolvedEndpoint()
        endpoint.struct_size = UInt32(MemoryLayout<DhResolvedEndpoint>.size)
        endpoint.family = DH_IP_FAMILY_IPV4
        endpoint.scope_id = 0
        endpoint.port = service.port
        endpoint.reserved = 0
        withUnsafeMutableBytes(of: &endpoint.address) { buffer in
            buffer.initializeMemory(as: UInt8.self, repeating: 0)
            for idx in 0 ..< min(4, ipv4Bytes.count) {
                buffer[idx] = ipv4Bytes[idx]
            }
        }

        let concatenatedTags = service.authTags.reduce(into: Data()) { $0.append($1) }
        var value = DhValidatedRemoteService()
        value.struct_size = UInt32(MemoryLayout<DhValidatedRemoteService>.size)
        value.abi_version = DH_ABI_VERSION
        value.endpoint = endpoint
        value.identifier = arena.bytes(service.identifier.uuidString)
        value.auth_tags = arena.bytes(concatenatedTags)
        value.wire_protocol_version = ValidatedRemotePairingService.wireProtocolVersion
        value.minimum_wire_protocol_version = ValidatedRemotePairingService.minimumWireProtocolVersion
        value.flags = ValidatedRemotePairingService.flags
        value.reserved = 0
        return value
    }

    private static func consumeError(_ err: inout OpaquePointer?, fallbackCode: String) -> DeviceHubError {
        defer {
            if err != nil {
                dh_error_free(&err)
            }
        }
        guard let active = err, let cStr = dh_error_json(active) else {
            return .nativeFailure(code: fallbackCode, stage: "native_boundary", message: "Native call failed.")
        }
        let jsonData = Data(String(cString: cStr).utf8)
        return NativeCallbackBox.decodeErrorJSON(jsonData)
    }
}

#else

/// Platform stub for macOS tests and watchOS targets where `DeviceHubFFI` is not linked.
public final class DeviceHubPhoneDriver: PhoneControl, @unchecked Sendable {
    public static let isAvailable: Bool = false

    public init() {}

    public var isConnected: Bool { false }

    public func startPairing(
        displayName: String = "Trillion",
        secretStore: PhoneSecretStore,
        onEvent: @escaping @Sendable (DeviceHubPairingEvent) -> Void
    ) async throws -> DeviceHubTargetRecord {
        throw DeviceHubError.unavailable
    }

    public func cancelPairing() {}

    public func disconnect() async {}

    public func observe(includeImage: Bool) async throws -> Observation {
        throw DeviceHubError.unavailable
    }

    public func perform(_ action: Action, decidedFrom observation: Observation) async throws {
        throw DeviceHubError.unavailable
    }

    public func sendBackspace() async throws {
        throw DeviceHubError.unavailable
    }
}

#endif
