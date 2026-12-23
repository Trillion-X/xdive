// PhoneControlSession.swift
//
// Third-Party Notices (Apache License 2.0):
// - CellUseTunnel (Tunnel/): vendored from the Apache-2.0 cell-use local packet tunnel
//   implementation (CellUsePacketTunnelProvider, CellUseTunnelController, LocalPacketRoute,
//   TunnelConfiguration).
// - Stardive Core (Protocol/, RunnerClient/, ActionModels/, AgentLoop/): vendored from the
//   Apache-2.0 Stardive pure-Swift phone-control core packages (StardiveProtocol, RunnerClient,
//   ActionModels, AgentLoop), with open-DATA model configuration and deterministic local
//   app-open command routing added for xDive.
// See docs/THIRD_PARTY_NOTICES_PHONE_CONTROL.md for full license text and notices.

import Combine
import Foundation
#if os(iOS)
@preconcurrency import NetworkExtension
import UIKit
#endif

/// High-level phase reported by `PhoneControlSession` to host surfaces (UI, Dynamic Island, orb).
public enum PhoneAgentPhase: String, Sendable, Codable, Equatable {
    case idle
    case listening
    case thinking
    case acting
    case confirming
    case done
    case error

    init(_ phase: AgentPhase) {
        switch phase {
        case .listening: self = .listening
        case .thinking: self = .thinking
        case .acting: self = .acting
        case .confirming: self = .confirming
        case .done: self = .done
        case .error: self = .error
        }
    }
}

/// Fallback `ActionModel` used when the user has not configured a model API key yet.
/// Deterministic `LocalCommand` utterances (`open <app>`, `home`, `scroll down`, `scroll up`, `stop`)
/// still execute immediately via `RunnerClient`; any multi-step utterance gets a clear setup prompt.
public struct LocalOnlyActionModel: ActionModel {
    public let name = "local-only"
    public let message: String

    public init(message: String = PhoneControlSession.missingAPIKeyMessage) {
        self.message = message
    }

    public func actions(for request: ModelRequest) -> AsyncThrowingStream<ModelEvent, Error> {
        let message = message
        return AsyncThrowingStream { continuation in
            continuation.yield(.action(.say(text: message)))
            continuation.yield(.action(.done(summary: message)))
            continuation.yield(.finished(ModelTiming(firstTokenMs: 0, firstActionMs: 0, totalMs: 0)))
            continuation.finish()
        }
    }
}

/// Main-actor session controller bridging the local tunnel, the on-device runner,
/// open-DATA model configuration, and the streaming `AgentLoop`.
@MainActor
public final class PhoneControlSession: ObservableObject {
    public nonisolated static let missingAPIKeyMessage =
        "Quick commands work now. Download a free on-device model or connect your own server in Settings for multi-step control."
    private static let modelProfileDefaultsKey = "ai.xdive.phone-control.model-profile.v1"
    private static let brainModeDefaultsKey = "ai.xdive.phone-control.brain-mode.v1"
    private static let maxLogLines = 40

    @Published public private(set) var tunnelStatus: String = "Off"
    @Published public private(set) var isTunnelConnected: Bool = false
    @Published public private(set) var isDeviceHubAvailable: Bool = DeviceHubPhoneDriver.isAvailable
    @Published public private(set) var isDeviceHubPaired: Bool = false
    @Published public private(set) var isDeviceHubConnected: Bool = false
    @Published public private(set) var isPairingDeviceHub: Bool = false
    @Published public private(set) var activePairingCode: String? = nil
    @Published public private(set) var pairingStatusText: String? = nil
    @Published public private(set) var activeEngineLabel: String = "Not Paired"
    @Published public private(set) var runnerReachable: Bool = false
    @Published public private(set) var isRunnerPaired: Bool = false
    @Published public private(set) var runnerDeviceID: String? = nil
    @Published public private(set) var runnerStatusText: String = "Not checked"
    @Published public private(set) var brainMode: PhoneBrainMode = .onDeviceLocal
    @Published public private(set) var modelProfile: PhoneModelProfile
    @Published public private(set) var hasAPIKey: Bool = false
    @Published public private(set) var isSessionActive: Bool = false
    @Published public private(set) var phase: PhoneAgentPhase = .idle
    @Published public private(set) var statusLabel: String = "Idle"
    @Published public private(set) var heardText: String = ""
    @Published public private(set) var lastActionText: String = ""
    @Published public private(set) var countdownSeconds: Int? = nil
    @Published public private(set) var problemText: String? = nil
    @Published public private(set) var recentLog: [String] = []

    /// Manages 100% on-device GGUF vision models (zero API key, offline).
    public let localModelStore: OnDeviceModelStore

    /// True when either a downloaded on-device model is active or a valid remote/self-hosted endpoint is configured.
    public var isModelReady: Bool {
        switch brainMode {
        case .onDeviceLocal:
            return localModelStore.isSelectedModelDownloaded
        case .remoteEndpoint:
            let hasEndpoint = !modelProfile.endpointURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            return hasEndpoint && (hasAPIKey || !modelProfile.requiresAPIKey)
        }
    }

    public var activeModelSummary: String {
        switch brainMode {
        case .onDeviceLocal:
            let selected = localModelStore.selectedModel
            return localModelStore.isSelectedModelDownloaded
                ? "\(selected.displayName) (On-Device)"
                : "Download On-Device Model"
        case .remoteEndpoint:
            return modelProfile.displayName
        }
    }

    private var storeCancellable: AnyCancellable?

    /// Invoked whenever phase, label, detail, or confirmation countdown changes.
    public var onActivityUpdate: ((_ phase: PhoneAgentPhase, _ label: String, _ detail: String, _ countdown: Int?) -> Void)?

    public let tunnelBundleID: String
    private let runnerHost: String
    private let runnerPort: Int
    private let secretStore: PhoneSecretStore
    private let userDefaults: UserDefaults
    private let probeSession: URLSession
    private let deviceHubDriver = DeviceHubPhoneDriver()

    #if os(iOS)
    private let tunnelController: CellUseTunnelController
    #endif

    private var loop: AgentLoop?
    private var statusTask: Task<Void, Never>?
    private var metricsTask: Task<Void, Never>?
    private var pairingTask: Task<Void, Never>?
    /// Optional custom `PhoneControl` factory used by unit tests to inject a fake phone.
    private let customPhoneFactory: (@Sendable () -> any PhoneControl)?

    public init(
        tunnelBundleID: String = (Bundle.main.bundleIdentifier ?? "ai.gettrillion.ios") + ".tunnel",
        runnerHost: String = "127.0.0.1",
        runnerPort: Int = 8200,
        secretStore: PhoneSecretStore = PhoneSecretStore(),
        userDefaults: UserDefaults = .standard
    ) {
        self.tunnelBundleID = tunnelBundleID
        self.runnerHost = runnerHost
        self.runnerPort = runnerPort
        self.secretStore = secretStore
        self.userDefaults = userDefaults
        self.customPhoneFactory = nil

        let probeConfig = URLSessionConfiguration.ephemeral
        probeConfig.connectionProxyDictionary = [:]
        probeConfig.urlCache = nil
        probeConfig.timeoutIntervalForRequest = 2.5
        probeConfig.timeoutIntervalForResource = 2.5
        self.probeSession = URLSession(configuration: probeConfig)

        #if os(iOS)
        self.tunnelController = CellUseTunnelController(providerBundleIdentifier: tunnelBundleID)
        #else
        self.tunnelStatus = "Unavailable"
        #endif

        let loadedProfile = Self.loadProfile(from: userDefaults) ?? .defaultProfile
        self.modelProfile = loadedProfile
        self.localModelStore = OnDeviceModelStore(userDefaults: userDefaults)
        if let rawMode = userDefaults.string(forKey: Self.brainModeDefaultsKey),
           let parsedMode = PhoneBrainMode(rawValue: rawMode) {
            self.brainMode = parsedMode
        } else {
            let existingKey = !(secretStore.get(loadedProfile.keychainKey)?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
            self.brainMode = existingKey ? .remoteEndpoint : .onDeviceLocal
        }
        self.isDeviceHubAvailable = DeviceHubPhoneDriver.isAvailable
        self.isDeviceHubPaired = secretStore.loadDeviceHubTargetRecord() != nil
        self.isDeviceHubConnected = false
        self.isRunnerPaired = secretStore.loadRunnerCredentials() != nil
        self.hasAPIKey = !(secretStore.get(loadedProfile.keychainKey)?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
        self.updateActiveEngineLabel()
        self.storeCancellable = localModelStore.objectWillChange.sink { [weak self] _ in
            self?.objectWillChange.send()
        }
    }

    /// Internal initializer for deterministic unit tests with a mock `PhoneControl`.
    init(
        tunnelBundleID: String = "ai.xdive.test.tunnel",
        runnerHost: String = "127.0.0.1",
        runnerPort: Int = 8200,
        secretStore: PhoneSecretStore,
        userDefaults: UserDefaults,
        phoneFactory: @escaping @Sendable () -> any PhoneControl
    ) {
        self.tunnelBundleID = tunnelBundleID
        self.runnerHost = runnerHost
        self.runnerPort = runnerPort
        self.secretStore = secretStore
        self.userDefaults = userDefaults
        self.customPhoneFactory = phoneFactory

        let probeConfig = URLSessionConfiguration.ephemeral
        probeConfig.connectionProxyDictionary = [:]
        probeConfig.urlCache = nil
        probeConfig.timeoutIntervalForRequest = 2.5
        probeConfig.timeoutIntervalForResource = 2.5
        self.probeSession = URLSession(configuration: probeConfig)

        #if os(iOS)
        self.tunnelController = CellUseTunnelController(providerBundleIdentifier: tunnelBundleID)
        #else
        self.tunnelStatus = "Unavailable"
        #endif

        let loadedProfile = Self.loadProfile(from: userDefaults) ?? .defaultProfile
        self.modelProfile = loadedProfile
        self.localModelStore = OnDeviceModelStore(userDefaults: userDefaults)
        if let rawMode = userDefaults.string(forKey: Self.brainModeDefaultsKey),
           let parsedMode = PhoneBrainMode(rawValue: rawMode) {
            self.brainMode = parsedMode
        } else {
            let existingKey = !(secretStore.get(loadedProfile.keychainKey)?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
            self.brainMode = existingKey ? .remoteEndpoint : .onDeviceLocal
        }
        self.isDeviceHubAvailable = DeviceHubPhoneDriver.isAvailable
        self.isDeviceHubPaired = secretStore.loadDeviceHubTargetRecord() != nil
        self.isDeviceHubConnected = false
        self.isRunnerPaired = secretStore.loadRunnerCredentials() != nil
        self.hasAPIKey = !(secretStore.get(loadedProfile.keychainKey)?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
        self.updateActiveEngineLabel()
        self.storeCancellable = localModelStore.objectWillChange.sink { [weak self] _ in
            self?.objectWillChange.send()
        }
    }

    deinit {
        statusTask?.cancel()
        metricsTask?.cancel()
        pairingTask?.cancel()
    }

    // MARK: - Status & Tunnel

    /// Refreshes tunnel state, DeviceHub zero-overlay pairing state, legacy runner probe, and API key presence.
    public func refreshStatus() async {
        await refreshTunnelStatus()

        isDeviceHubAvailable = DeviceHubPhoneDriver.isAvailable
        isDeviceHubPaired = secretStore.loadDeviceHubTargetRecord() != nil
        isDeviceHubConnected = deviceHubDriver.isConnected

        let hasCreds = secretStore.loadRunnerCredentials() != nil
        isRunnerPaired = hasCreds
        localModelStore.refreshInstalledState()
        hasAPIKey = !(secretStore.get(modelProfile.keychainKey)?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)

        let probe = await probeRunnerWhoAmI()
        runnerReachable = probe.reachable
        runnerDeviceID = probe.deviceID
        if probe.reachable {
            runnerStatusText = hasCreds ? "Ready (Paired)" : "Reachable (Pair Required)"
        } else {
            runnerStatusText = "Not reachable on \(runnerHost):\(runnerPort)"
        }
        updateActiveEngineLabel()
    }

    public func connectTunnel() async {
        #if os(iOS)
        tunnelStatus = "Connecting"
        isTunnelConnected = false
        problemText = nil
        appendLog("Connecting TrillionTunnel…")
        do {
            try await tunnelController.connect(
                configuration: .standard,
                displayName: "TrillionTunnel"
            )
            tunnelStatus = "Connected"
            isTunnelConnected = true
            appendLog("Tunnel connected.")
            await refreshStatus()
        } catch {
            let description = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            tunnelStatus = "Off"
            isTunnelConnected = false
            problemText = description
            appendLog("Tunnel error: \(description)")
        }
        #else
        tunnelStatus = "Unavailable"
        isTunnelConnected = false
        appendLog("Local packet tunnel is only available on iOS.")
        #endif
    }

    public func disconnectTunnel() {
        #if os(iOS)
        tunnelController.disconnect()
        tunnelStatus = "Off"
        isTunnelConnected = false
        isDeviceHubConnected = false
        appendLog("Tunnel disconnected.")
        #else
        tunnelStatus = "Unavailable"
        isTunnelConnected = false
        #endif
    }

    // MARK: - Zero-Overlay Pairing (Primary Engine)

    /// Connects `TrillionTunnel`, starts `DeviceHubPhoneDriver` local RemotePairing, displays the 6-digit PIN
    /// via `activePairingCode`, and stores the verified peer record in Keychain.
    public func startZeroOverlayPairing() async {
        guard DeviceHubPhoneDriver.isAvailable else {
            let message = DeviceHubError.unavailable.errorDescription ?? "Direct tunnel pairing unavailable."
            problemText = message
            pairingStatusText = message
            appendLog(message)
            return
        }

        cancelZeroOverlayPairing()
        problemText = nil
        isPairingDeviceHub = true
        activePairingCode = nil
        pairingStatusText = "Connecting TrillionTunnel…"
        appendLog("Starting zero-overlay direct tunnel pairing…")

        #if os(iOS)
        do {
            tunnelStatus = "Connecting"
            try await tunnelController.connect(
                configuration: .standard,
                displayName: "TrillionTunnel"
            )
            tunnelStatus = "Connected"
            isTunnelConnected = true
            appendLog("TrillionTunnel connected.")
        } catch {
            let description = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            tunnelStatus = "Off"
            isTunnelConnected = false
            isPairingDeviceHub = false
            activePairingCode = nil
            problemText = description
            pairingStatusText = "Tunnel error: \(description)"
            appendLog("Tunnel failed during pairing: \(description)")
            return
        }
        #endif

        pairingStatusText = "Starting local pairing listener…"
        let driver = deviceHubDriver
        let store = secretStore

        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            #if os(iOS)
            var bgTaskID: UIBackgroundTaskIdentifier = .invalid
            bgTaskID = UIApplication.shared.beginBackgroundTask(withName: "xdive-pairing") { [weak self] in
                Task { @MainActor [weak self] in
                    self?.cancelZeroOverlayPairing()
                }
            }
            defer {
                if bgTaskID != .invalid {
                    UIApplication.shared.endBackgroundTask(bgTaskID)
                    bgTaskID = .invalid
                }
            }
            #endif
            do {
                let record = try await driver.startPairing(
                    displayName: "Trillion",
                    secretStore: store
                ) { [weak self] event in
                    Task { @MainActor [weak self] in
                        self?.handlePairingEvent(event)
                    }
                }
                self.isDeviceHubPaired = true
                self.isPairingDeviceHub = false
                self.activePairingCode = nil
                self.pairingStatusText = "Paired with \(record.displayName)"
                self.problemText = nil
                self.updateActiveEngineLabel()
                self.appendLog("Zero-overlay pairing complete (\(record.displayName)).")
            } catch is CancellationError {
                self.isPairingDeviceHub = false
                self.activePairingCode = nil
                self.pairingStatusText = "Pairing cancelled"
                self.appendLog("Zero-overlay pairing cancelled.")
            } catch {
                let description = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
                self.isDeviceHubPaired = false
                self.isPairingDeviceHub = false
                self.activePairingCode = nil
                self.problemText = description
                self.pairingStatusText = "Pairing failed: \(description)"
                self.appendLog("Zero-overlay pairing failed: \(description)")
            }
        }
        pairingTask = task
        await task.value
        if pairingTask == task {
            pairingTask = nil
        }
    }

    public func cancelZeroOverlayPairing() {
        pairingTask?.cancel()
        pairingTask = nil
        deviceHubDriver.cancelPairing()
        isPairingDeviceHub = false
        activePairingCode = nil
        pairingStatusText = nil
    }

    public func unpairZeroOverlay() {
        cancelZeroOverlayPairing()
        _ = secretStore.removeDeviceHubTargetRecord()
        isDeviceHubPaired = false
        isDeviceHubConnected = false
        pairingStatusText = nil
        updateActiveEngineLabel()
        appendLog("Removed zero-overlay direct tunnel pairing.")
        Task {
            await deviceHubDriver.disconnect()
            if isSessionActive {
                await stopSession()
            }
        }
    }

    private func handlePairingEvent(_ event: DeviceHubPairingEvent) {
        switch event {
        case .started:
            pairingStatusText = "Binding local pairing listener…"
        case .listenerReady(let port):
            pairingStatusText = "Advertising on port \(port) — waiting for iPhone pairing prompt…"
            appendLog("Pairable host published on port \(port).")
        case .code(let pin):
            let formatted = Self.formatPairingCode(pin)
            activePairingCode = formatted
            pairingStatusText = "Enter code \(formatted) on your iPhone"
            appendLog("Pairing code ready.")
        case .provisionalSaved:
            isDeviceHubPaired = true
            pairingStatusText = "Finalizing pairing…"
            updateActiveEngineLabel()
        case .paired(let record):
            isDeviceHubPaired = true
            isPairingDeviceHub = false
            activePairingCode = nil
            pairingStatusText = "Paired with \(record.displayName)"
            updateActiveEngineLabel()
        case .cancelled:
            isPairingDeviceHub = false
            activePairingCode = nil
            pairingStatusText = "Pairing cancelled"
        }
    }

    private static func formatPairingCode(_ raw: String) -> String {
        let digits = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard digits.count == 6 else { return digits }
        let idx = digits.index(digits.startIndex, offsetBy: 3)
        return "\(digits[..<idx]) \(digits[idx...])"
    }

    private func updateActiveEngineLabel() {
        if isDeviceHubPaired {
            activeEngineLabel = "Direct Tunnel (No Overlay)"
        } else if runnerReachable && isRunnerPaired {
            activeEngineLabel = "Legacy Runner"
        } else {
            activeEngineLabel = "Not Paired"
        }
    }

    // MARK: - Legacy Runner Pairing (Secondary Fallback)

    public func pairRunner() async {
        problemText = nil
        runnerStatusText = "Waiting for approval on phone…"
        appendLog("Requesting pairing with runner on \(runnerHost):\(runnerPort)…")
        do {
            let client = RunnerClient(host: runnerHost, port: runnerPort, credentials: nil)
            let creds = try await client.pair(clientName: "xDive")
            _ = secretStore.saveRunnerCredentials(creds)
            isRunnerPaired = true
            runnerReachable = true
            runnerStatusText = "Ready (Paired)"
            updateActiveEngineLabel()
            appendLog("Paired with runner (\(creds.tokenID)).")
        } catch {
            let description = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            problemText = description
            runnerStatusText = "Pairing failed"
            appendLog("Pairing failed: \(description)")
        }
    }

    public func unpairRunner() {
        _ = secretStore.removeRunnerCredentials()
        isRunnerPaired = false
        runnerStatusText = runnerReachable ? "Reachable (Pair Required)" : "Not paired"
        updateActiveEngineLabel()
        appendLog("Removed runner pairing credentials.")
        if isSessionActive && !isDeviceHubPaired {
            Task { await stopSession() }
        }
    }

    // MARK: - Open-DATA Model Config & On-Device Mode

    public func setBrainMode(_ mode: PhoneBrainMode) {
        brainMode = mode
        userDefaults.set(mode.rawValue, forKey: Self.brainModeDefaultsKey)
        appendLog(mode == .onDeviceLocal ? "Switched to on-device local model." : "Switched to remote/self-hosted endpoint.")
        if isSessionActive {
            Task { await rebuildSessionLoop() }
        }
    }

    public func saveModelConfig(profile: PhoneModelProfile, apiKey: String?) {
        modelProfile = profile
        Self.saveProfile(profile, to: userDefaults)
        brainMode = .remoteEndpoint
        userDefaults.set(PhoneBrainMode.remoteEndpoint.rawValue, forKey: Self.brainModeDefaultsKey)
        if let apiKey {
            let trimmed = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                _ = secretStore.set(trimmed, for: profile.keychainKey)
            }
        }
        hasAPIKey = !(secretStore.get(profile.keychainKey)?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
        appendLog("Saved model config: \(profile.displayName) (\(profile.modelID)).")

        if isSessionActive {
            Task { await rebuildSessionLoop() }
        }
    }

    public func clearAPIKey() {
        _ = secretStore.remove(modelProfile.keychainKey)
        hasAPIKey = false
        appendLog("Cleared stored model API key.")
        if isSessionActive {
            Task { await rebuildSessionLoop() }
        }
    }

    public func testModelKey(profile: PhoneModelProfile, apiKey: String) async -> Result<String, Error> {
        let trimmed = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        let keyToTest = trimmed.isEmpty ? (secretStore.get(profile.keychainKey) ?? "") : trimmed
        do {
            let message = try await PhoneModelTester.testConnection(profile: profile, apiKey: keyToTest)
            appendLog("Model check passed: \(message)")
            return .success(message)
        } catch {
            appendLog("Model check failed: \(error.localizedDescription)")
            return .failure(error)
        }
    }

    // MARK: - Session Lifecycle & Voice Input

    public func startSession() async {
        problemText = nil
        isDeviceHubAvailable = DeviceHubPhoneDriver.isAvailable
        let storedTarget = secretStore.loadDeviceHubTargetRecord()
        isDeviceHubPaired = storedTarget != nil
        isRunnerPaired = secretStore.loadRunnerCredentials() != nil

        let phone: any PhoneControl
        if let customPhoneFactory {
            phone = customPhoneFactory()
        } else if let target = storedTarget {
            // PRIMARY ENGINE: Zero-overlay direct tunnel via DeviceHubFFI.
            #if os(iOS) && canImport(DeviceHubFFI)
            guard let controller = secretStore.loadDeviceHubControllerIdentity() else {
                let message = "Controller identity missing. Re-pair Direct Tunnel in Setup."
                failStart(label: "Pairing Needed", message: message)
                return
            }
            if !deviceHubDriver.isConnected {
                phase = .thinking
                statusLabel = "Connecting"
                appendLog("Connecting zero-overlay direct tunnel…")
                emitActivity(phase: .thinking, label: "Connecting", detail: "Connecting direct tunnel…", countdown: nil)
                do {
                    try await deviceHubDriver.connect(
                        target: target,
                        controller: controller,
                        tunnel: tunnelController,
                        secretStore: secretStore
                    )
                    tunnelStatus = "Connected"
                    isTunnelConnected = true
                    isDeviceHubConnected = true
                    updateActiveEngineLabel()
                    appendLog("Direct tunnel connected (zero overlay).")
                } catch {
                    let description = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
                    isDeviceHubConnected = false
                    failStart(label: "Connection Failed", message: description)
                    return
                }
            }
            phone = deviceHubDriver
            #else
            failStart(
                label: "Unavailable",
                message: DeviceHubError.unavailable.errorDescription ?? "Direct tunnel requires iOS."
            )
            return
            #endif
        } else {
            // SECONDARY FALLBACK: Legacy RunnerClient ONLY when !isDeviceHubPaired && runnerReachable && isRunnerPaired.
            if isRunnerPaired && !runnerReachable {
                let probe = await probeRunnerWhoAmI()
                runnerReachable = probe.reachable
                runnerDeviceID = probe.deviceID
            }
            updateActiveEngineLabel()
            guard !isDeviceHubPaired,
                  runnerReachable,
                  isRunnerPaired,
                  let creds = secretStore.loadRunnerCredentials() else {
                let message = "Pair Direct Tunnel (No Overlay) in Phone Control Setup before starting."
                failStart(label: "Pairing Needed", message: message)
                return
            }
            phone = RunnerClient(host: runnerHost, port: runnerPort, credentials: creds)
        }

        let actionModel = makeActionModel()
        let newLoop = AgentLoop(phone: phone, model: actionModel)
        attach(loop: newLoop)
        isSessionActive = true
        phase = .listening
        statusLabel = "Listening"
        countdownSeconds = nil
        updateActiveEngineLabel()
        appendLog("Phone control session started (\(activeEngineLabel), \(actionModel.name)).")
        emitActivity(phase: .listening, label: statusLabel, detail: "", countdown: nil)
    }

    public func stopSession() async {
        statusTask?.cancel()
        metricsTask?.cancel()
        statusTask = nil
        metricsTask = nil
        if let activeLoop = loop {
            await activeLoop.stop()
        }
        loop = nil
        if deviceHubDriver.isConnected {
            await deviceHubDriver.disconnect()
        }
        OnDeviceVisionActionModel.unloadCachedEngine()
        isDeviceHubConnected = false
        isSessionActive = false
        phase = .idle
        statusLabel = "Idle"
        countdownSeconds = nil
        appendLog("Phone control session stopped.")
        emitActivity(phase: .idle, label: "Idle", detail: "", countdown: nil)
    }

    private func failStart(label: String, message: String) {
        phase = .error
        statusLabel = label
        problemText = message
        lastActionText = message
        appendLog(message)
        emitActivity(phase: .error, label: label, detail: message, countdown: nil)
    }

    public func handlePartial(_ text: String) async {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        heardText = trimmed
        guard let activeLoop = loop else { return }
        // Only run speculative mid-sentence turns on fast remote endpoints (not heavy local Metal prefills).
        guard brainMode == .remoteEndpoint && isModelReady else { return }
        await activeLoop.handle(partial: trimmed)
    }

    public func handleUtterance(_ text: String) async {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        heardText = trimmed
        problemText = nil
        appendLog("Heard: \(trimmed)")

        let localCommand = LocalCommand(utterance: trimmed)
        if !isModelReady && localCommand == nil {
            phase = .done
            statusLabel = "Model Needed"
            lastActionText = Self.missingAPIKeyMessage
            problemText = Self.missingAPIKeyMessage
            countdownSeconds = nil
            appendLog(Self.missingAPIKeyMessage)
            emitActivity(phase: .done, label: statusLabel, detail: Self.missingAPIKeyMessage, countdown: nil)
            return
        }

        if !isSessionActive || loop == nil {
            await startSession()
        }
        guard let activeLoop = loop else { return }
        await activeLoop.handle(utterance: trimmed)
    }

    public func cancelPendingConfirmation() async {
        await loop?.cancelPendingConfirmation()
        countdownSeconds = nil
    }

    // MARK: - Private Helpers

    private func rebuildSessionLoop() async {
        guard isSessionActive else { return }
        await stopSession()
        await startSession()
    }

    private func makeActionModel() -> any ActionModel {
        localModelStore.refreshInstalledState()
        if brainMode == .onDeviceLocal {
            let selected = localModelStore.selectedModel
            if localModelStore.isSelectedModelDownloaded {
                let files = localModelStore.paths(for: selected)
                return OnDeviceVisionActionModel(
                    name: selected.displayName,
                    modelURL: files.model,
                    mmprojURL: files.mmproj
                )
            }
            return LocalOnlyActionModel()
        }

        let key = secretStore.get(modelProfile.keychainKey)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        hasAPIKey = !key.isEmpty
        guard (!key.isEmpty || !modelProfile.requiresAPIKey),
              let url = URL(string: modelProfile.endpointURL.trimmingCharacters(in: .whitespacesAndNewlines)),
              let scheme = url.scheme?.lowercased(),
              scheme == "https" || scheme == "http" else {
            return LocalOnlyActionModel()
        }
        let config = ChatCompletionsActionModel.Configuration(
            endpoint: url,
            apiKey: key,
            model: modelProfile.modelID,
            name: modelProfile.displayName,
            timeout: max(5, modelProfile.timeoutSeconds),
            sendsScreenshot: modelProfile.sendsScreenshot,
            coordinates: modelProfile.resolvedCoordinates
        )
        return RetryingActionModel(ChatCompletionsActionModel(config), retries: 1)
    }

    private func attach(loop newLoop: AgentLoop) {
        statusTask?.cancel()
        metricsTask?.cancel()
        self.loop = newLoop

        statusTask = Task { [weak self] in
            for await status in newLoop.statuses {
                guard !Task.isCancelled, let self else { break }
                self.apply(status)
            }
        }

        metricsTask = Task { [weak self] in
            for await metric in newLoop.metrics {
                guard !Task.isCancelled, let self else { break }
                let duration = String(format: "%.1fs", metric.totalTime)
                switch metric.outcome {
                case .done:
                    self.appendLog("Task done in \(duration) (\(metric.actions) actions).")
                case .failed(let detail):
                    self.appendLog("Task failed in \(duration): \(detail)")
                case .interrupted:
                    self.appendLog("Task interrupted after \(duration).")
                }
            }
        }
    }

    private func apply(_ status: AgentStatus) {
        let mappedPhase = PhoneAgentPhase(status.phase)
        phase = mappedPhase
        statusLabel = status.label
        countdownSeconds = status.countdown.map { Int($0.rounded(.up)) }

        if !status.detail.isEmpty {
            lastActionText = status.detail
        } else if mappedPhase == .acting || mappedPhase == .done {
            lastActionText = status.label
        }

        if mappedPhase == .error {
            problemText = status.detail.isEmpty ? status.label : status.detail
        } else if mappedPhase == .acting || mappedPhase == .done {
            problemText = nil
        }

        if mappedPhase != .listening {
            let line = status.detail.isEmpty ? status.label : "\(status.label): \(status.detail)"
            appendLog(line)
        }

        emitActivity(phase: mappedPhase, label: status.label, detail: status.detail, countdown: countdownSeconds)
    }

    private func emitActivity(phase: PhoneAgentPhase, label: String, detail: String, countdown: Int?) {
        onActivityUpdate?(phase, label, detail, countdown)
    }

    private func appendLog(_ line: String) {
        let cleaned = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return }
        recentLog.append(cleaned)
        if recentLog.count > Self.maxLogLines {
            recentLog.removeFirst(recentLog.count - Self.maxLogLines)
        }
    }

    private func refreshTunnelStatus() async {
        #if os(iOS)
        var status = tunnelController.status
        if status == .invalid, let managers = try? await NETunnelProviderManager.loadAllFromPreferences() {
            if let match = managers.first(where: {
                ($0.protocolConfiguration as? NETunnelProviderProtocol)?.providerBundleIdentifier == tunnelBundleID
            }) {
                status = match.connection.status
            }
        }
        switch status {
        case .connected:
            tunnelStatus = "Connected"
            isTunnelConnected = true
        case .connecting, .reasserting:
            tunnelStatus = "Connecting"
            isTunnelConnected = false
        case .disconnected, .disconnecting, .invalid:
            tunnelStatus = "Off"
            isTunnelConnected = false
        @unknown default:
            tunnelStatus = "Off"
            isTunnelConnected = false
        }
        #else
        tunnelStatus = "Unavailable"
        isTunnelConnected = false
        #endif
    }

    private func probeRunnerWhoAmI() async -> (reachable: Bool, deviceID: String?) {
        var components = URLComponents()
        components.scheme = "http"
        components.host = runnerHost
        components.port = runnerPort
        components.path = "/whoami"
        guard let url = components.url else { return (false, nil) }

        var request = URLRequest(url: url, timeoutInterval: 2.5)
        request.httpMethod = "GET"
        do {
            let (data, response) = try await probeSession.data(for: request)
            guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
                return (false, nil)
            }
            var deviceID: String? = nil
            if let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                deviceID = (json["device_id"] as? String)
                    ?? (json["deviceID"] as? String)
                    ?? (json["udid"] as? String)
                    ?? (json["name"] as? String)
            }
            return (true, deviceID)
        } catch {
            return (false, nil)
        }
    }

    private static func loadProfile(from defaults: UserDefaults) -> PhoneModelProfile? {
        guard let data = defaults.data(forKey: modelProfileDefaultsKey) else { return nil }
        return try? JSONDecoder().decode(PhoneModelProfile.self, from: data)
    }

    private static func saveProfile(_ profile: PhoneModelProfile, to defaults: UserDefaults) {
        if let data = try? JSONEncoder().encode(profile) {
            defaults.set(data, forKey: modelProfileDefaultsKey)
        }
    }
}
