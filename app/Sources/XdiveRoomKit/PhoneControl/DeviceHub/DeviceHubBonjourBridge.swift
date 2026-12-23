#if os(iOS)
import Foundation

/// Validated RemotePairing endpoint discovered over local Bonjour (`_remotepairing._tcp.`).
public struct DeviceHubDiscoveredService: Equatable, Sendable {
    public let identifier: UUID
    public let port: UInt16
    public let authTags: [Data]

    public init(identifier: UUID, port: UInt16, authTags: [Data]) {
        self.identifier = identifier
        self.port = port
        self.authTags = authTags
    }
}

/// Main-actor Foundation `NetService` publisher for `_remotepairing-pairable-host._tcp.`.
@MainActor
public final class DeviceHubBonjourPublisher {
    private let delegateBridge = PublisherDelegateBridge()

    public init() {}

    public func publish(_ advertisement: PairableHostAdvertisement, timeoutSeconds: TimeInterval = 10) async throws {
        stop()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                delegateBridge.start(
                    advertisement: advertisement,
                    timeoutSeconds: timeoutSeconds,
                    continuation: continuation
                )
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.stop()
            }
        }
    }

    public func stop() {
        delegateBridge.stop()
    }
}

/// Main-actor Foundation `NetServiceBrowser` resolver for `_remotepairing._tcp.`.
@MainActor
public final class DeviceHubBonjourBrowser {
    private let delegateBridge = BrowserDelegateBridge()

    public init() {}

    /// Browses `_remotepairing._tcp.` in `"local."`, validates TXT `identifier` & `authTag`s against
    /// `peerAlternateIRK`, and returns the advertised TCP port, UUID, and auth tags.
    public func discover(
        matchingPeerAlternateIRK peerAlternateIRK: Data,
        timeoutSeconds: TimeInterval = 10
    ) async throws -> DeviceHubDiscoveredService {
        guard peerAlternateIRK.count == 16, peerAlternateIRK.contains(where: { $0 != 0 }) else {
            throw DeviceHubError.invalidArgument("Stored target alternate IRK is invalid.")
        }
        stop()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                delegateBridge.start(
                    peerAlternateIRK: peerAlternateIRK,
                    timeoutSeconds: timeoutSeconds,
                    continuation: continuation
                )
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.stop()
            }
        }
    }

    public func stop() {
        delegateBridge.stop()
    }
}

// MARK: - Publisher Delegate Bridge

@MainActor
private final class PublisherDelegateBridge: NSObject, NetServiceDelegate {
    private var service: NetService?
    private var continuation: CheckedContinuation<Void, Error>?
    private var timeoutTask: Task<Void, Never>?

    func start(
        advertisement: PairableHostAdvertisement,
        timeoutSeconds: TimeInterval,
        continuation: CheckedContinuation<Void, Error>
    ) {
        let netService = NetService(
            domain: "local.",
            type: advertisement.serviceType,
            name: advertisement.serviceName,
            port: Int32(advertisement.listenerPort)
        )
        guard netService.setTXTRecord(advertisement.txtRecord) else {
            continuation.resume(throwing: DeviceHubError.bonjourFailed("Failed to attach RemotePairing TXT record."))
            return
        }

        self.service = netService
        self.continuation = continuation
        netService.delegate = self
        netService.includesPeerToPeer = true
        netService.schedule(in: .main, forMode: .common)
        netService.publish(options: .noAutoRename)

        timeoutTask = Task { @MainActor [weak self] in
            let nanos = UInt64(max(1, timeoutSeconds) * 1_000_000_000)
            try? await Task.sleep(nanoseconds: nanos)
            guard !Task.isCancelled, let self, self.continuation != nil else { return }
            self.finish(with: .failure(DeviceHubError.bonjourFailed(
                "Timed out publishing local pairing service. Verify Local Network permission and Wi-Fi."
            )))
            self.stop()
        }
    }

    func stop() {
        timeoutTask?.cancel()
        timeoutTask = nil
        if let service {
            service.delegate = nil
            service.stop()
            self.service = nil
        }
        finish(with: .failure(CancellationError()))
    }

    nonisolated func netServiceDidPublish(_ sender: NetService) {
        Task { @MainActor [weak self] in
            guard let self, self.service === sender else { return }
            self.timeoutTask?.cancel()
            self.timeoutTask = nil
            self.finish(with: .success(()))
        }
    }

    nonisolated func netService(_ sender: NetService, didNotPublish errorDict: [String: NSNumber]) {
        let code = errorDict[NetService.errorCode]?.intValue ?? -72000
        Task { @MainActor [weak self] in
            guard let self, self.service === sender else { return }
            self.timeoutTask?.cancel()
            self.timeoutTask = nil
            self.finish(with: .failure(DeviceHubError.bonjourFailed(
                "Bonjour publish failed (code \(code)). Allow Local Network access in Settings."
            )))
            self.stop()
        }
    }

    private func finish(with result: Result<Void, Error>) {
        guard let pending = continuation else { return }
        continuation = nil
        pending.resume(with: result)
    }
}

// MARK: - Browser Delegate Bridge

@MainActor
private final class BrowserDelegateBridge: NSObject, NetServiceBrowserDelegate, NetServiceDelegate {
    private var browser: NetServiceBrowser?
    private var pendingServices: [ObjectIdentifier: NetService] = [:]
    private var peerAlternateIRK = Data()
    private var continuation: CheckedContinuation<DeviceHubDiscoveredService, Error>?
    private var timeoutTask: Task<Void, Never>?

    func start(
        peerAlternateIRK: Data,
        timeoutSeconds: TimeInterval,
        continuation: CheckedContinuation<DeviceHubDiscoveredService, Error>
    ) {
        self.peerAlternateIRK = peerAlternateIRK
        self.continuation = continuation

        let browser = NetServiceBrowser()
        self.browser = browser
        browser.delegate = self
        browser.includesPeerToPeer = true
        browser.searchForServices(
            ofType: ValidatedRemotePairingService.serviceType,
            inDomain: "local."
        )

        timeoutTask = Task { @MainActor [weak self] in
            let nanos = UInt64(max(1, timeoutSeconds) * 1_000_000_000)
            try? await Task.sleep(nanoseconds: nanos)
            guard !Task.isCancelled, let self, self.continuation != nil else { return }
            self.finish(with: .failure(DeviceHubError.discoveryTimedOut(
                "Could not find this iPhone's local RemotePairing service within \(Int(timeoutSeconds))s. Ensure Wi-Fi, Local Network permission, and Developer Mode are enabled."
            )))
            self.stop()
        }
    }

    func stop() {
        timeoutTask?.cancel()
        timeoutTask = nil
        if let browser {
            browser.delegate = nil
            browser.stop()
            self.browser = nil
        }
        for service in pendingServices.values {
            service.delegate = nil
            service.stop()
        }
        pendingServices.removeAll()
        finish(with: .failure(CancellationError()))
    }

    nonisolated func netServiceBrowser(
        _ browser: NetServiceBrowser,
        didFind service: NetService,
        moreComing: Bool
    ) {
        Task { @MainActor [weak self] in
            guard let self, self.browser === browser, self.continuation != nil else { return }
            self.pendingServices[ObjectIdentifier(service)] = service
            service.delegate = self
            service.includesPeerToPeer = true
            service.resolve(withTimeout: 8)
        }
    }

    nonisolated func netServiceBrowser(
        _ browser: NetServiceBrowser,
        didRemove service: NetService,
        moreComing: Bool
    ) {
        Task { @MainActor [weak self] in
            guard let self, self.browser === browser else { return }
            self.pendingServices.removeValue(forKey: ObjectIdentifier(service))
            service.delegate = nil
            service.stop()
        }
    }

    nonisolated func netServiceBrowser(
        _ browser: NetServiceBrowser,
        didNotSearch errorDict: [String: NSNumber]
    ) {
        let code = errorDict[NetService.errorCode]?.intValue ?? -72000
        Task { @MainActor [weak self] in
            guard let self, self.browser === browser else { return }
            self.finish(with: .failure(DeviceHubError.bonjourFailed(
                "Bonjour browse failed (code \(code)). Check Wi-Fi and Local Network permission."
            )))
            self.stop()
        }
    }

    nonisolated func netServiceDidResolveAddress(_ sender: NetService) {
        let name = sender.name
        let hostName = sender.hostName
        let port = sender.port
        let txtData = sender.txtRecordData()
        Task { @MainActor [weak self] in
            guard let self, self.continuation != nil, let txtData else { return }
            do {
                let validated = try ValidatedRemotePairingService(
                    serviceName: name,
                    hostName: hostName,
                    port: port,
                    txtRecord: txtData
                )
                guard validated.matches(peerAlternateIRK: self.peerAlternateIRK) else {
                    return
                }
                let discovered = DeviceHubDiscoveredService(
                    identifier: validated.identifierUUID,
                    port: validated.port,
                    authTags: validated.authTags
                )
                self.finish(with: .success(discovered))
                self.stop()
            } catch {
                // Ignore unrelated or malformed peer announcements and keep listening until timeout.
            }
        }
    }

    nonisolated func netService(_ sender: NetService, didNotResolve errorDict: [String: NSNumber]) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.pendingServices.removeValue(forKey: ObjectIdentifier(sender))
            sender.delegate = nil
        }
    }

    private func finish(with result: Result<DeviceHubDiscoveredService, Error>) {
        guard let pending = continuation else { return }
        continuation = nil
        timeoutTask?.cancel()
        timeoutTask = nil
        pending.resume(with: result)
    }
}
#endif
