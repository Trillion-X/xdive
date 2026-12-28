// ScreenLookMacChrome/SoundPlayer.swift
//
// The one sound player for the Mac apps. It routes each sound to the chosen CoreAudio output, or holds it back when that
// output is gone (fail closed). It keeps at most `keptSounds` voices, ducks the others while a priority sound plays,
// limits peaks, and speaks private-ear words. Every folder, label, number and name comes from SoundPlayerSettings and
// the shared catalog. It answers every request with what happened, and why when nothing played.
// Output-only graph: no microphone is touched.

#if os(macOS)
import AppKit
import AudioToolbox
import AVFoundation
import CoreAudio
import Foundation

// MARK: - CoreAudio Output Device Info

public struct AudioOutputDeviceInfo: Identifiable, Equatable, Sendable {
    public var id: String { uid }
    public let uid: String
    public let deviceID: AudioDeviceID
    public let name: String
    public let transport: String // "bluetooth" | "wired_headphones" | "built_in_speakers" | "virtual" | "external"
    public let isPrivateEarRecommended: Bool
    public let isVirtualBus: Bool
    public let isBuiltInSpeaker: Bool
    public let isDefault: Bool

    public init(
        uid: String,
        deviceID: AudioDeviceID,
        name: String,
        transport: String,
        isPrivateEarRecommended: Bool,
        isVirtualBus: Bool,
        isBuiltInSpeaker: Bool,
        isDefault: Bool
    ) {
        self.uid = uid
        self.deviceID = deviceID
        self.name = name
        self.transport = transport
        self.isPrivateEarRecommended = isPrivateEarRecommended
        self.isVirtualBus = isVirtualBus
        self.isBuiltInSpeaker = isBuiltInSpeaker
        self.isDefault = isDefault
    }
}

// MARK: - Sendable Box & Listener Lifetime Helpers

private struct UncheckedSendablePCMBuffer: @unchecked Sendable {
    let buffer: AVAudioPCMBuffer
}

private final class OneShotAudioConverterInput: @unchecked Sendable {
    private var buffer: AVAudioPCMBuffer?

    init(_ buffer: AVAudioPCMBuffer) {
        self.buffer = buffer
    }

    func nextBuffer() -> AVAudioPCMBuffer? {
        defer { buffer = nil }
        return buffer
    }
}

private final class EngineListenerRegistry: @unchecked Sendable {
    /// Where macOS says that an output came, went or died. Never the main queue: macOS waits until the listener has answered,
    /// and a main thread that changes the output at that moment waits for macOS, so both would stand still for ever.
    static let queue = DispatchQueue(label: "sound-player.outputs")

    var hardwareBlocks: [(AudioObjectID, AudioObjectPropertyAddress, AudioObjectPropertyListenerBlock)] = []
    var aliveBlock: (AudioObjectID, AudioObjectPropertyAddress, AudioObjectPropertyListenerBlock)?
    var configObserver: NSObjectProtocol?

    func removeAliveListener() {
        guard let entry = aliveBlock else { return }
        var addr = entry.1
        AudioObjectRemovePropertyListenerBlock(entry.0, &addr, Self.queue, entry.2)
        aliveBlock = nil
    }

    func removeAll() {
        removeAliveListener()
        for entry in hardwareBlocks {
            var addr = entry.1
            AudioObjectRemovePropertyListenerBlock(entry.0, &addr, Self.queue, entry.2)
        }
        hardwareBlocks.removeAll()
        if let observer = configObserver {
            NotificationCenter.default.removeObserver(observer)
            configObserver = nil
        }
    }

    deinit {
        removeAll()
    }
}

// MARK: - SoundPlayer

@MainActor
public final class SoundPlayer: ObservableObject {
    /// What to say when chimes would play into a virtual bus. The app that records the desktop names it here,
    /// before it first plays a sound.
    public static var virtualDefaultAdvice = "Pick headphones to avoid desktop capture bleed"
    public static var virtualBusAdvice = "May bleed into desktop audio capture"

    public static func virtualBusWarning(_ name: String, isSystemDefault: Bool) -> String {
        isSystemDefault
            ? "System Default is virtual bus (\(name)) · \(virtualDefaultAdvice)"
            : "Virtual bus selected (\(name)) · \(virtualBusAdvice)"
    }

    // MARK: Published State

    @Published public private(set) var outputDevices: [AudioOutputDeviceInfo] = []
    @Published public var selectedDeviceUID: String = ""
    @Published public var disconnectPolicy: String = "fail_closed_hud_only"
    @Published public private(set) var audioRouteWarning: String? = nil
    @Published public var desktopAudioLeakWarning: String? = nil
    @Published public private(set) var missingAssetPaths: Set<String> = []
    @Published public private(set) var lastPlayedLabel: String? = nil
    /// Why the catalog could not be used, or nil. While it is set, only sounds named by a file or a made-up path can play.
    @Published public private(set) var catalogProblem: String? = nil

    // MARK: Settings & Catalog

    public let settings: SoundPlayerSettings
    public let catalog: SoundCatalog
    public let catalogURL: URL?
    private let presetSet: SoundPresetSet?
    private let sharedPackRoots: [URL]

    // MARK: Audio Engine Graph (Strictly Output-Only)

    private let engine = AVAudioEngine()
    /// Sounds somebody holds on to and lets go again: long ones, ones that go round, ones that stop at once.
    public private(set) lazy var held = HeldSounds(engine: engine) { [weak self] in
        guard let self else { return false }
        return prepareRoute() == nil
    }
    private let normalPlayers: [AVAudioPlayerNode]
    private let priorityPlayer = AVAudioPlayerNode()
    private let chimeSubMixer = AVAudioMixerNode()
    private let peakLimiter: AVAudioUnitEffect

    private var isGraphAttached = false
    private var isGraphConnected = false
    private var graphFormat: AVAudioFormat = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2)!
    private var boundDeviceID: AudioDeviceID = kAudioObjectUnknown

    // Rest
    private var restTask: Task<Void, Never>?
    private var quietLooks = 0
    /// True while the speaker is in use for this app's sounds.
    public var holdsTheSpeaker: Bool { engine.isRunning }

    // Voice pool bookkeeping
    private var voices: SoundVoicePool

    // Priority & ducking (-10 dB = 10^(-10/20) ~= 0.31622777)
    private static let duckedSubMixerGain: Float = 0.31622777
    private var priorityPendingBuffers: Int = 0
    private var priorityToken: UInt64 = 0
    private var duckRampTask: Task<Void, Never>?

    /// A sound tells when it was sent out, not when it was heard. For "heard", macOS keeps a timer per sound, and stopping a
    /// player waits for a free worker thread to put each of them away. While all workers are busy, the app would stand still.
    static let tellsWhen: AVAudioPlayerNodeCompletionCallbackType = .dataRendered

    // Private-ear speech
    /// macOS's voice, made with the first words to say. Each one keeps a thread of its own, and letting it go can hold the
    /// main thread until a Swift worker is free: forever, when they all wait for the main thread.
    private(set) var speechSynthesizer: AVSpeechSynthesizer?
    private var activeTtsSessionToken: UInt64 = 0

    // Decoded buffer cache (keyed by file path or by made-up sound, max 48 entries)
    private var decodedBufferCache: [String: AVAudioPCMBuffer] = [:]
    private var decodedBufferCacheOrder: [String] = []
    private let maxCachedBuffers = 48

    private var hasDesktopAudioCapture: Bool = false
    private let listenerRegistry = EngineListenerRegistry()

    // MARK: Init

    public init(settings: SoundPlayerSettings) {
        self.settings = settings

        var loaded = SoundCatalog.empty
        var problem: String? = nil
        let url = settings.catalogURL ?? Self.discoverCatalogURL()
        if let url {
            do {
                loaded = try SoundCatalog.load(from: url)
            } catch {
                problem = "\(error)"
            }
        } else {
            problem = "\(SoundCatalogError.unreadable(path: "sound-design-catalog.json beside this package"))"
        }
        catalog = loaded
        catalogURL = url
        presetSet = loaded.set(settings.chimeSet)

        var roots: [URL] = []
        if let url {
            roots.append(url.deletingLastPathComponent().appendingPathComponent("sound-packs", isDirectory: true))
        }
        if let bundled = Bundle.main.resourceURL?.appendingPathComponent("sound-packs", isDirectory: true) {
            roots.append(bundled)
        }
        sharedPackRoots = roots.map(\.standardizedFileURL)

        let voiceCount = max(1, settings.keptSounds - 1)
        normalPlayers = (0..<voiceCount).map { _ in AVAudioPlayerNode() }
        voices = SoundVoicePool(capacity: voiceCount)

        let limiterDesc = AudioComponentDescription(
            componentType: kAudioUnitType_Effect,
            componentSubType: kAudioUnitSubType_PeakLimiter,
            componentManufacturer: kAudioUnitManufacturer_Apple,
            componentFlags: 0,
            componentFlagsMask: 0
        )
        peakLimiter = AVAudioUnitEffect(audioComponentDescription: limiterDesc)
        catalogProblem = problem

        installCoreAudioListeners()
        installEngineConfigurationObserver()
        refreshOutputDevices()
    }

    /// The shared catalog beside this package, or the one in the app bundle. Nil when neither exists.
    nonisolated public static func discoverCatalogURL() -> URL? {
        #if DEBUG  // a shipped app never holds the folder it was built in
        let sourceDir = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        let beside = sourceDir
            .appendingPathComponent("../../../../../capture-and-play-live-audio/read-data/sound-design-catalog.json")
            .standardizedFileURL
        if FileManager.default.fileExists(atPath: beside.path) {
            return beside
        }
        #endif
        if let bundled = Bundle.main.resourceURL?.appendingPathComponent("sound-design-catalog.json"),
           FileManager.default.fileExists(atPath: bundled.path) {
            return bundled
        }
        return nil
    }

    // MARK: - CoreAudio Device Enumeration & Classification

    public func refreshOutputDevices() {
        let defaultOutID = Self.readDefaultOutputDeviceID()
        let allIDs = Self.readAllAudioDeviceIDs()
        var discovered: [AudioOutputDeviceInfo] = []

        for devID in allIDs {
            guard Self.isDeviceAlive(devID) else { continue }
            guard Self.outputChannelCount(for: devID) > 0, !Self.isMadeForThisAppOnly(devID) else { continue }
            guard let uid = Self.readStringProperty(devID, selector: kAudioDevicePropertyDeviceUID), !uid.isEmpty else {
                continue
            }
            let name = Self.readStringProperty(devID, selector: kAudioObjectPropertyName) ?? uid
            let transportRaw = Self.readUInt32Property(devID, selector: kAudioDevicePropertyTransportType) ?? 0
            let classification = Self.classifyDevice(
                deviceID: devID,
                name: name,
                transportType: transportRaw
            )

            discovered.append(
                AudioOutputDeviceInfo(
                    uid: uid,
                    deviceID: devID,
                    name: name,
                    transport: classification.transport,
                    isPrivateEarRecommended: classification.isPrivateEarRecommended,
                    isVirtualBus: classification.isVirtualBus,
                    isBuiltInSpeaker: classification.isBuiltInSpeaker,
                    isDefault: devID == defaultOutID
                )
            )
        }

        discovered.sort { lhs, rhs in
            let lhsRank = Self.sortRank(for: lhs)
            let rhsRank = Self.sortRank(for: rhs)
            if lhsRank != rhsRank { return lhsRank < rhsRank }
            if lhs.isDefault != rhs.isDefault { return lhs.isDefault }
            return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
        }

        outputDevices = discovered
        reconcileRouteAfterTopologyUpdate()
    }

    public func selectOutputDevice(uid: String) {
        let normalized = uid.trimmingCharacters(in: .whitespacesAndNewlines)
        selectedDeviceUID = normalized
        reconcileRouteAfterTopologyUpdate(forceRebind: true)
    }

    public func applyPrefs(_ prefs: AlertPrefs) {
        let policyChanged = disconnectPolicy != prefs.disconnectPolicy
        let uidChanged = selectedDeviceUID != prefs.outputDeviceUID.trimmingCharacters(in: .whitespacesAndNewlines)

        disconnectPolicy = prefs.disconnectPolicy
        selectedDeviceUID = prefs.outputDeviceUID.trimmingCharacters(in: .whitespacesAndNewlines)

        if outputDevices.isEmpty {
            refreshOutputDevices()
        } else {
            reconcileRouteAfterTopologyUpdate(forceRebind: policyChanged || uidChanged)
        }
    }

    public func updateDesktopAudioCaptureHint(hasDesktopAudioCapture: Bool) {
        self.hasDesktopAudioCapture = hasDesktopAudioCapture
        guard hasDesktopAudioCapture else {
            desktopAudioLeakWarning = nil
            return
        }

        if selectedDeviceUID.isEmpty {
            desktopAudioLeakWarning = "Desktop audio capture is active · Pick dedicated headphones to keep chimes private"
            return
        }

        if let selected = outputDevices.first(where: { $0.uid == selectedDeviceUID }) {
            if selected.isVirtualBus {
                desktopAudioLeakWarning = "Desktop audio capture may include \(selected.name) · Switch to dedicated headphones"
            } else if selected.isDefault {
                desktopAudioLeakWarning = "Desktop audio capture includes System Default (\(selected.name)) · Pick non-default headphones or use Application Audio Capture"
            } else if selected.isBuiltInSpeaker {
                desktopAudioLeakWarning = "Built-in speakers selected while desktop audio capture is active · Switch to headphones"
            } else {
                desktopAudioLeakWarning = nil
            }
        } else {
            // Selected device is offline: fail-closed holds the sound; only a fallback policy can bleed
            if disconnectPolicy == "fail_closed_hud_only" {
                desktopAudioLeakWarning = nil
            } else {
                desktopAudioLeakWarning = "Selected device offline while desktop audio capture is active · Fallback may bleed into capture"
            }
        }
    }

    // MARK: - Playing

    /// The app's panic mute. While it is on, no request plays (previews still do). Set it from the app's mute switch.
    @Published public var panicMuted: Bool = false

    /// Plays one request, or says why it did not. The gate (panic mute, muted, silent, quiet hours, rule) is checked first.
    @discardableResult
    public func play(_ request: SoundRequest) -> SoundOutcome {
        let pack = resolvedPack(request.packId)
        let rule = resolvedRule(request.rule)
        if let hold = SoundGate.hold(request, pack: pack, rule: rule, panicMuted: panicMuted) {
            return .heldBack(hold)
        }
        if request.headphonesOnly, !routeIsHeadphones {
            return .heldBack(.notHeadphones)
        }
        return playCore(
            eventId: request.eventId,
            uri: request.uri,
            ttsText: request.ttsText ?? "",
            gain: SoundLevels.gain(master: request.masterVolume, rule: request.volume, curve: settings.loudnessCurve),
            pan: Float(max(-1.0, min(1.0, request.pan))),
            isPriority: request.isPriority,
            pack: pack
        )
    }

    /// What a request would do, without touching the output: the gate, then the sound it would use. Same order and
    /// answers as `play`, minus the output route and the engine, so a check or a test never makes a sound.
    public func answer(_ request: SoundRequest) -> SoundAnswer {
        let pack = resolvedPack(request.packId)
        let rule = resolvedRule(request.rule)
        if let hold = SoundGate.hold(request, pack: pack, rule: rule) {
            return .held(hold)
        }
        if request.headphonesOnly, !routeIsHeadphones {
            return .held(.notHeadphones)
        }
        return answerCore(
            eventId: request.eventId,
            uri: request.uri,
            gain: SoundLevels.gain(master: request.masterVolume, rule: request.volume, curve: settings.loudnessCurve),
            pack: pack,
            filesOnly: false
        )
    }

    /// What a preview would do, without touching the output. Same numbers as `previewEvent` and `previewSound`.
    public func answerPreview(eventId: String, uri: String, volume: Double, masterVolume: Double, packId: String?) -> SoundAnswer {
        let floor = eventId.isEmpty ? settings.previewFloorRule : settings.previewFloorEvent
        guard volume > 0.001, masterVolume > 0.001 else { return .held(.muted) }
        let pack = resolvedPack(packId)
        let silentPack = pack.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "silent"
        let ruleVolume = SoundLevels.previewVolume(volume, floor: floor)
        return answerCore(
            eventId: eventId,
            uri: uri,
            gain: SoundLevels.gain(master: masterVolume, rule: ruleVolume, curve: settings.loudnessCurve),
            pack: pack,
            filesOnly: silentPack
        )
    }

    private func answerCore(eventId: String, uri: String, gain: Float, pack: String, filesOnly: Bool) -> SoundAnswer {
        let trimmedURI = uri.trimmingCharacters(in: .whitespacesAndNewlines)
        let lowerURI = trimmedURI.lowercased()
        if lowerURI == "silent" { return .held(.silentSound) }
        if lowerURI == "tts:say" { return .held(.noSound(reason: "Speech is not checked here.")) }
        if let sound = resolveSound(eventId: eventId, uri: trimmedURI, pack: pack, filesOnly: filesOnly) {
            return .wouldPlay(label: sound.label, file: sound.file, gain: gain)
        }
        return .held(.noSound(reason: "Nothing could be found or made for \(eventId) in pack \(pack)."))
    }

    /// Preview of one event: plays its sound now, whatever the rule says, at no less than the event preview floor.
    @discardableResult
    public func previewEvent(_ eventId: String, uri: String = "", volume: Double, masterVolume: Double, packId: String? = nil) -> SoundOutcome {
        previewCore(
            eventId: eventId, uri: uri, volume: volume, masterVolume: masterVolume,
            floor: settings.previewFloorEvent, packId: packId
        )
    }

    /// Preview of one rule: plays the rule's sound now, at no less than the rule preview floor.
    @discardableResult
    public func previewSound(uri: String, volume: Double, masterVolume: Double) -> SoundOutcome {
        let trimmed = uri.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .heldBack(.noSound(reason: "No sound is chosen for this preview.")) }
        guard trimmed.lowercased() != "silent" else { return .heldBack(.silentSound) }
        let isSpeech = trimmed.lowercased() == "tts:say"
        return previewCore(
            eventId: "", uri: trimmed, ttsText: isSpeech ? "Private ear alert preview." : nil,
            isPriority: isSpeech, volume: volume, masterVolume: masterVolume,
            floor: settings.previewFloorRule, packId: nil
        )
    }

    /// True while the output the sound goes to is headphones. With no output chosen, the System Default is the output.
    public var routeIsHeadphones: Bool {
        let info = selectedDeviceUID.isEmpty
            ? outputDevices.first(where: \.isDefault)
            : outputDevices.first(where: { $0.uid == selectedDeviceUID })
        return info.map { SoundRoute.isHeadphones(transport: $0.transport) } ?? false
    }

    public func stopAllVoices() {
        stopSpeech()

        voices.stopAll()
        for player in normalPlayers {
            player.stop()
        }

        priorityToken &+= 1
        priorityPendingBuffers = 0
        priorityPlayer.stop()

        duckRampTask?.cancel()
        duckRampTask = nil
        chimeSubMixer.outputVolume = 1.0
    }

    private func resolvedPack(_ packId: String?) -> String {
        guard let packId, !packId.isEmpty else { return catalog.defaultPack }
        return packId
    }

    /// The rule a request names. `general` follows the general rule. An unknown rule id is closed (its predicate is false).
    private func resolvedRule(_ id: String) -> SoundRule {
        let wanted = id == SoundRequest.general ? (settings.generalWhenToFire ?? catalog.defaultRule) : id
        if let rule = catalog.rule(wanted) {
            return rule
        }
        return SoundRule(id: wanted, label: wanted, predicate: "false")
    }

    @discardableResult
    private func previewCore(
        eventId: String,
        uri: String,
        ttsText: String? = nil,
        isPriority: Bool = false,
        volume: Double,
        masterVolume: Double,
        floor: Double,
        packId: String?
    ) -> SoundOutcome {
        guard volume > 0.001, masterVolume > 0.001 else { return .heldBack(.muted) }
        let pack = resolvedPack(packId)
        // A silent pack still plays a file the person presses play on (explicit file or the event's own file in their folder).
        let silentPack = pack.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "silent"
        let ruleVolume = SoundLevels.previewVolume(volume, floor: floor)
        return playCore(
            eventId: eventId,
            uri: uri,
            ttsText: ttsText ?? "",
            gain: SoundLevels.gain(master: masterVolume, rule: ruleVolume, curve: settings.loudnessCurve),
            pan: 0,
            isPriority: isPriority,
            pack: pack,
            filesOnly: silentPack
        )
    }

    private func playCore(
        eventId: String,
        uri: String,
        ttsText: String,
        gain: Float,
        pan: Float,
        isPriority: Bool,
        pack: String,
        filesOnly: Bool = false
    ) -> SoundOutcome {
        if let hold = prepareRoute() {
            return .heldBack(hold)
        }

        let trimmedURI = uri.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedTTS = ttsText.trimmingCharacters(in: .whitespacesAndNewlines)
        let lowerURI = trimmedURI.lowercased()
        var label: String? = nil

        if lowerURI != "silent" && lowerURI != "tts:say" {
            if let sound = resolveSound(eventId: eventId, uri: trimmedURI, pack: pack, filesOnly: filesOnly),
               let converted = convertBufferToGraphFormat(sound.buffer) {
                if isPriority {
                    scheduleOnPriorityPlayer(buffer: converted, gain: gain, pan: pan)
                } else {
                    scheduleOnNormalPool(buffer: converted, baseGain: gain, pan: pan)
                }
                label = sound.label
                lastPlayedLabel = sound.label
            }
        }

        if !trimmedTTS.isEmpty, speakPrivateEarTTS(text: trimmedTTS, gain: gain, pan: pan) {
            if label == nil {
                label = "Private-Ear TTS"
                lastPlayedLabel = label
            }
        }

        if let label {
            return .played(label: label)
        }
        return .heldBack(.noSound(reason: "Nothing could be found or made for \(eventId) in pack \(pack)."))
    }

    // MARK: - Route Management, Fail-Closed Disconnect & Auto-Heal

    private func reconcileRouteAfterTopologyUpdate(forceRebind: Bool = false) {
        defer {
            updateDesktopAudioCaptureHint(hasDesktopAudioCapture: hasDesktopAudioCapture)
        }

        if selectedDeviceUID.isEmpty {
            // System Default Output mode
            let defaultID = Self.readDefaultOutputDeviceID()
            if defaultID == kAudioObjectUnknown {
                stopEngineAndVoicesForDisconnect(warning: "No audio output device available · Chimes paused (HUD active)")
                return
            }

            if forceRebind || boundDeviceID != defaultID {
                rebindEngineToDevice(deviceID: defaultID)
            }

            if let defaultInfo = outputDevices.first(where: { $0.deviceID == defaultID }) {
                if defaultInfo.isVirtualBus {
                    audioRouteWarning = Self.virtualBusWarning(defaultInfo.name, isSystemDefault: true)
                } else {
                    audioRouteWarning = nil
                }
            } else {
                audioRouteWarning = nil
            }
            return
        }

        // Specific CoreAudio UID selected
        let translatedID = Self.translateUIDToDeviceID(selectedDeviceUID)
        let matchingInfo = outputDevices.first(where: { $0.uid == selectedDeviceUID })
        let resolvedDeviceID: AudioDeviceID? = {
            if let info = matchingInfo, Self.isDeviceAlive(info.deviceID), Self.outputChannelCount(for: info.deviceID) > 0 {
                return info.deviceID
            }
            if translatedID != kAudioObjectUnknown,
               Self.isDeviceAlive(translatedID),
               Self.outputChannelCount(for: translatedID) > 0
            {
                return translatedID
            }
            return nil
        }()

        guard let liveDeviceID = resolvedDeviceID else {
            // Selected device is disconnected or dead
            if disconnectPolicy == "fail_closed_hud_only" {
                stopEngineAndVoicesForDisconnect(
                    warning: "Selected headphones disconnected · Chimes paused (HUD active)"
                )
            } else {
                let fallbackID = Self.readDefaultOutputDeviceID()
                if fallbackID != kAudioObjectUnknown {
                    if forceRebind || boundDeviceID != fallbackID {
                        rebindEngineToDevice(deviceID: fallbackID)
                    }
                    audioRouteWarning = "Selected audio device disconnected · Using System Default"
                } else {
                    stopEngineAndVoicesForDisconnect(
                        warning: "Selected headphones disconnected · Chimes paused (HUD active)"
                    )
                }
            }
            return
        }

        // Device is alive (or just reconnected: auto-heal)
        if forceRebind || boundDeviceID != liveDeviceID {
            rebindEngineToDevice(deviceID: liveDeviceID)
        }

        if let info = matchingInfo {
            if info.isVirtualBus {
                audioRouteWarning = Self.virtualBusWarning(info.name, isSystemDefault: false)
            } else if info.isBuiltInSpeaker {
                audioRouteWarning = "Built-in speakers selected · Chimes may bleed into your mic"
            } else {
                audioRouteWarning = nil
            }
        } else {
            audioRouteWarning = nil
        }
    }

    private func stopEngineAndVoicesForDisconnect(warning: String) {
        stopAllVoices()
        held.letGo()
        if engine.isRunning {
            engine.stop()
        }
        boundDeviceID = kAudioObjectUnknown
        listenerRegistry.removeAliveListener()
        audioRouteWarning = warning
    }

    /// Checks the chosen output right before playing, moves or holds the sound, and starts the engine.
    /// Returns the hold when no sound can go out, or nil when the engine is ready.
    private func prepareRoute() -> SoundHold? {
        let selectedLive: Bool = {
            guard !selectedDeviceUID.isEmpty else { return false }
            let id = Self.translateUIDToDeviceID(selectedDeviceUID)
            return id != kAudioObjectUnknown && Self.isDeviceAlive(id) && Self.outputChannelCount(for: id) > 0
        }()
        let defaultID = Self.readDefaultOutputDeviceID()

        switch SoundRoute.choose(
            selectedUID: selectedDeviceUID,
            selectedIsLive: selectedLive,
            defaultIsLive: defaultID != kAudioObjectUnknown,
            failClosed: disconnectPolicy == "fail_closed_hud_only"
        ) {
        case .selected:
            let liveID = Self.translateUIDToDeviceID(selectedDeviceUID)
            if boundDeviceID != liveID {
                rebindEngineToDevice(deviceID: liveID)
                audioRouteWarning = nil
            }
        case .systemDefault(let warning):
            if boundDeviceID != defaultID {
                rebindEngineToDevice(deviceID: defaultID)
            }
            if let warning {
                audioRouteWarning = warning
            }
        case .heldBack(let warning):
            stopEngineAndVoicesForDisconnect(warning: warning)
            return .noSpeaker(warning: warning)
        }

        if !isGraphConnected {
            rebuildAudioGraph()
        }

        restWhenQuiet()
        if !engine.isRunning {
            do {
                engine.prepare()
                try engine.start()
            } catch {
                // One retry after graph rebuild (handles a sudden sample-rate switch)
                rebuildAudioGraph()
                do {
                    engine.prepare()
                    try engine.start()
                } catch {
                    return .noSound(reason: "The audio engine would not start on the chosen output.")
                }
            }
        }
        return nil
    }

    /// While an engine runs, macOS counts the speaker as used, and the Mac never goes to sleep by itself. So this one stops when
    /// two looks in a row find nothing playing (at the first, the end of a sound may still be on its way to the headphones), and
    /// the next sound starts it again, 40 ms later. The engine's own isAutoShutdownEnabled keeps the speaker (macOS 27.4).
    private func restWhenQuiet() {
        quietLooks = 0
        guard restTask == nil else { return }
        restTask = Task { @MainActor [weak self] in
            while true {
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                guard let self else { return }
                let plays = voices.activeCount > 0 || priorityPendingBuffers > 0 || !held.ids.isEmpty || speechSynthesizer?.isSpeaking == true
                quietLooks = plays ? 0 : quietLooks + 1
                guard quietLooks >= 2 || !engine.isRunning else { continue }
                if engine.isRunning {
                    stopAllVoices()
                    engine.stop()
                }
                restTask = nil
                return
            }
        }
    }

    private func rebindEngineToDevice(deviceID: AudioDeviceID) {
        stopAllVoices()
        if engine.isRunning {
            engine.stop()
        }

        attachNodesIfNeeded()

        if let outputAU = engine.outputNode.audioUnit {
            var devID = deviceID
            let status = AudioUnitSetProperty(
                outputAU,
                kAudioOutputUnitProperty_CurrentDevice,
                kAudioUnitScope_Global,
                0,
                &devID,
                UInt32(MemoryLayout<AudioDeviceID>.size)
            )
            if status == noErr {
                boundDeviceID = deviceID
                installAliveListener(for: deviceID)
            } else {
                boundDeviceID = kAudioObjectUnknown
            }
        }

        rebuildAudioGraph()
    }

    private func attachNodesIfNeeded() {
        guard !isGraphAttached else { return }
        for player in normalPlayers {
            engine.attach(player)
        }
        engine.attach(priorityPlayer)
        engine.attach(chimeSubMixer)
        engine.attach(peakLimiter)
        isGraphAttached = true
    }

    private func rebuildAudioGraph() {
        attachNodesIfNeeded()

        if engine.isRunning {
            engine.stop()
        }

        let hwFormat = engine.outputNode.outputFormat(forBus: 0)
        let sampleRate = hwFormat.sampleRate > 0 ? hwFormat.sampleRate : 48_000.0
        let channels = AVAudioChannelCount(min(max(Int(hwFormat.channelCount), 1), 2))
        let targetFormat = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: channels)
            ?? AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2)!
        graphFormat = targetFormat

        // Disconnect previous connections cleanly before reconnecting with updated format
        for player in normalPlayers {
            engine.disconnectNodeOutput(player)
        }
        engine.disconnectNodeOutput(priorityPlayer)
        engine.disconnectNodeOutput(chimeSubMixer)
        engine.disconnectNodeOutput(engine.mainMixerNode)
        engine.disconnectNodeOutput(peakLimiter)

        // Graph topology:
        // normalPlayers[0..n] -> chimeSubMixer -> engine.mainMixerNode -> peakLimiter -> engine.outputNode
        // priorityPlayer      ------------------> engine.mainMixerNode -> peakLimiter -> engine.outputNode
        for player in normalPlayers {
            engine.connect(player, to: chimeSubMixer, format: targetFormat)
        }
        engine.connect(chimeSubMixer, to: engine.mainMixerNode, format: targetFormat)
        engine.connect(priorityPlayer, to: engine.mainMixerNode, format: targetFormat)
        engine.connect(engine.mainMixerNode, to: peakLimiter, format: targetFormat)
        engine.connect(peakLimiter, to: engine.outputNode, format: targetFormat)

        // Apple PeakLimiter (-1.0 dBFS headroom + 5ms attack + 40ms release)
        chimeSubMixer.outputVolume = 1.0
        engine.mainMixerNode.outputVolume = Float(settings.outputLevel) // -1.0 dBFS ceiling headroom by default
        configurePeakLimiter()

        isGraphConnected = true
        if !held.ids.isEmpty { Task { @MainActor [weak self] in self?.held.reconnect() } }
    }

    private func configurePeakLimiter() {
        let au = peakLimiter.audioUnit
        AudioUnitSetParameter(au, kLimiterParam_AttackTime, kAudioUnitScope_Global, 0, 0.005, 0)
        AudioUnitSetParameter(au, kLimiterParam_DecayTime, kAudioUnitScope_Global, 0, 0.040, 0)
        AudioUnitSetParameter(au, kLimiterParam_PreGain, kAudioUnitScope_Global, 0, 0.0, 0)
    }

    // MARK: - Voice Pool Scheduling, Polyphony Scaling & Ducking

    private func scheduleOnNormalPool(buffer: AVAudioPCMBuffer, baseGain: Float, pan: Float) {
        let claim = voices.claim(gain: baseGain, now: DispatchTime.now().uptimeNanoseconds)
        let player = normalPlayers[claim.slot]
        player.pan = pan
        rebalanceNormalPolyphonyVolumes()

        let slot = claim.slot
        let token = claim.token
        // When no player is free, the new sound cuts off the oldest one.
        player.scheduleBuffer(buffer, at: nil, options: claim.stolen ? .interrupts : [], completionCallbackType: Self.tellsWhen) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.handleNormalSlotFinished(slot: slot, token: token)
            }
        }

        if !player.isPlaying {
            player.play()
        }
    }

    private func handleNormalSlotFinished(slot: Int, token: UInt64) {
        guard voices.finish(slot: slot, token: token) else { return }
        rebalanceNormalPolyphonyVolumes()
    }

    private func rebalanceNormalPolyphonyVolumes() {
        for (slot, volume) in voices.volumes() {
            normalPlayers[slot].volume = volume
        }
    }

    private func scheduleOnPriorityPlayer(buffer: AVAudioPCMBuffer, gain: Float, pan: Float) {
        let token = priorityToken
        priorityPendingBuffers += 1
        engageDucking()

        priorityPlayer.volume = min(1.0, gain)
        priorityPlayer.pan = pan

        priorityPlayer.scheduleBuffer(buffer, at: nil, options: [], completionCallbackType: Self.tellsWhen) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.handlePriorityBufferFinished(token: token)
            }
        }

        if !priorityPlayer.isPlaying {
            priorityPlayer.play()
        }
    }

    private func handlePriorityBufferFinished(token: UInt64) {
        guard token == priorityToken else { return }
        priorityPendingBuffers = max(0, priorityPendingBuffers - 1)
        if priorityPendingBuffers == 0 {
            releaseDucking()
        }
    }

    private func engageDucking() {
        duckRampTask?.cancel()
        let startVol = chimeSubMixer.outputVolume
        let targetVol = Self.duckedSubMixerGain
        if abs(startVol - targetVol) < 0.005 {
            chimeSubMixer.outputVolume = targetVol
            return
        }
        duckRampTask = Task { @MainActor [weak self] in
            let steps = 5
            for step in 1...steps {
                if Task.isCancelled { return }
                let t = Float(step) / Float(steps)
                self?.chimeSubMixer.outputVolume = startVol + (targetVol - startVol) * t
                try? await Task.sleep(nanoseconds: 5_000_000) // 25ms total
            }
            self?.chimeSubMixer.outputVolume = targetVol
        }
    }

    private func releaseDucking() {
        duckRampTask?.cancel()
        let startVol = chimeSubMixer.outputVolume
        let targetVol: Float = 1.0
        if abs(startVol - targetVol) < 0.005 {
            chimeSubMixer.outputVolume = targetVol
            return
        }
        duckRampTask = Task { @MainActor [weak self] in
            let steps = 12
            for step in 1...steps {
                if Task.isCancelled { return }
                let t = Float(step) / Float(steps)
                self?.chimeSubMixer.outputVolume = startVol + (targetVol - startVol) * t
                try? await Task.sleep(nanoseconds: 15_000_000) // 180ms total
            }
            self?.chimeSubMixer.outputVolume = targetVol
        }
    }

    // MARK: - Private-Ear Speech (Routed Through Priority AVAudioPlayerNode)

    @discardableResult
    private func speakPrivateEarTTS(text: String, gain: Float, pan: Float) -> Bool {
        let cleaned = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return false }

        stopSpeech()
        let sessionToken = activeTtsSessionToken
        let voice = speechSynthesizer ?? AVSpeechSynthesizer()
        speechSynthesizer = voice

        let utterance = AVSpeechUtterance(string: cleaned)
        utterance.rate = AVSpeechUtteranceDefaultSpeechRate
        utterance.volume = 1.0

        voice.write(utterance) { [weak self] audioBuffer in
            guard let pcm = audioBuffer as? AVAudioPCMBuffer, pcm.frameLength > 0 else {
                return
            }
            guard let copied = Self.copyPCMBuffer(pcm) else { return }
            let box = UncheckedSendablePCMBuffer(buffer: copied)
            Task { @MainActor [weak self] in
                guard let self, self.activeTtsSessionToken == sessionToken else { return }
                guard self.prepareRoute() == nil else { return }
                if let converted = self.convertBufferToGraphFormat(box.buffer) {
                    self.scheduleOnPriorityPlayer(buffer: converted, gain: gain, pan: pan)
                }
            }
        }

        return true
    }

    /// Ends what is being said, and drops the words still on their way.
    private func stopSpeech() {
        activeTtsSessionToken &+= 1
        if let speechSynthesizer, speechSynthesizer.isSpeaking {
            speechSynthesizer.stopSpeaking(at: .immediate)
        }
    }

    // MARK: - Finding and Making the Sound

    /// The first step of the plan that loads or makes a buffer, with its label. Nil when no step works.
    private func resolveSound(eventId: String, uri: String, pack: String, filesOnly: Bool = false) -> (buffer: AVAudioPCMBuffer, label: String, file: String?)? {
        let presetURI = presetSet.flatMap { catalog.presetURI(for: uri, in: $0) }
        let steps = SoundFiles.plan(
            eventId: eventId,
            uri: uri,
            presetURI: presetURI,
            pack: pack,
            defaultPack: catalog.defaultPack,
            places: settings.places,
            sharedPackRoots: sharedPackRoots,
            fallbackFileName: settings.fallbackFileName,
            kinds: catalog.fileKinds
        )
        for step in steps where !filesOnly || step.isFile {
            if let made = make(step, eventId: eventId, pack: pack) {
                return made
            }
        }
        return nil
    }

    private func make(_ step: SoundPlanStep, eventId: String, pack: String) -> (buffer: AVAudioPCMBuffer, label: String, file: String?)? {
        switch step {
        case .explicitFile(let url):
            if let decoded = loadValidatedAudioFileBuffer(atPath: url.path) {
                missingAssetPaths.remove(url.path)
                return (decoded, Self.humanize(url.deletingPathExtension().lastPathComponent), url.path)
            }
            missingAssetPaths.insert(url.path)
            return nil

        case .eventFile(let url), .packFile(let url):
            guard let decoded = loadValidatedAudioFileBuffer(atPath: url.path) else { return nil }
            return (decoded, Self.humanize(url.deletingPathExtension().lastPathComponent), url.path)

        case .fallbackFile(let url, let fallbackPack):
            guard let decoded = loadValidatedAudioFileBuffer(atPath: url.path) else { return nil }
            let packName = catalog.pack(fallbackPack)?.label ?? Self.humanize(fallbackPack)
            return (decoded, "\(packName) · Fallback", url.path)

        case .preset(let uri):
            guard let set = presetSet, let preset = set.presets.first(where: { $0.uri == uri }) else { return nil }
            guard let buffer = makeBuffer(
                SoundMaker.samples(notes: preset.notes, profile: set.profile),
                cacheKey: "preset|\(set.id)|\(uri)"
            ) else { return nil }
            return (buffer, preset.label, nil)

        case .madeUp(let event):
            guard let set = presetSet,
                  let made = catalog.madeUpNotes(eventId: event, in: set, packId: pack, pitched: settings.pitchMadeUpSounds),
                  let buffer = makeBuffer(
                      SoundMaker.samples(notes: made.notes, profile: set.eventProfile),
                      cacheKey: "made|\(set.id)|\(event)|\(pack)"
                  )
            else { return nil }
            let label = settings.labels[event] ?? catalog.event(event)?.label ?? made.presetLabel ?? Self.humanize(event)
            return (buffer, label, nil)
        }
    }

    /// Copies the samples into a buffer at their own rate, through the cache.
    private func makeBuffer(_ makeSamples: @autoclosure () -> SoundSamples, cacheKey: String) -> AVAudioPCMBuffer? {
        if let cached = decodedBufferCache[cacheKey] {
            return cached
        }
        let samples = makeSamples()
        guard samples.frameCount > 0,
              let format = AVAudioFormat(standardFormatWithSampleRate: Double(samples.sampleRate), channels: AVAudioChannelCount(samples.channels.count)),
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.frameCount)),
              let data = buffer.floatChannelData
        else {
            return nil
        }
        buffer.frameLength = AVAudioFrameCount(samples.frameCount)
        for (channelIndex, channel) in samples.channels.enumerated() {
            for i in 0..<channel.count {
                data[channelIndex][i] = channel[i]
            }
        }
        storeCachedBuffer(buffer, key: cacheKey)
        return buffer
    }

    private func loadValidatedAudioFileBuffer(atPath path: String) -> AVAudioPCMBuffer? {
        if let cached = decodedBufferCache[path] {
            return cached
        }

        let fm = FileManager.default
        guard fm.fileExists(atPath: path) else { return nil }
        guard let attrs = try? fm.attributesOfItem(atPath: path),
              let fileSize = attrs[.size] as? NSNumber,
              fileSize.intValue > 44
        else {
            return nil
        }

        let url = URL(fileURLWithPath: path)
        guard let audioFile = try? AVAudioFile(forReading: url) else { return nil }
        let frameCount = AVAudioFrameCount(min(audioFile.length, AVAudioFramePosition(48_000 * 30)))
        guard frameCount > 0 else { return nil }

        let procFormat = audioFile.processingFormat
        guard let buffer = AVAudioPCMBuffer(pcmFormat: procFormat, frameCapacity: frameCount) else {
            return nil
        }

        do {
            try audioFile.read(into: buffer, frameCount: frameCount)
        } catch {
            return nil
        }

        guard buffer.frameLength > 0 else { return nil }
        Self.applyEdgeMicroFade(buffer: buffer)
        storeCachedBuffer(buffer, key: path)
        return buffer
    }

    private func storeCachedBuffer(_ buffer: AVAudioPCMBuffer, key: String) {
        if decodedBufferCache[key] == nil {
            decodedBufferCacheOrder.append(key)
        }
        decodedBufferCache[key] = buffer
        while decodedBufferCacheOrder.count > maxCachedBuffers {
            let evicted = decodedBufferCacheOrder.removeFirst()
            decodedBufferCache.removeValue(forKey: evicted)
        }
    }

    // MARK: - Sound Discovery & Custom Sound Files

    public func discoverAllSounds() -> [AlertSoundCatalogItem] {
        var items: [AlertSoundCatalogItem] = []
        let kinds = catalog.fileKinds
        let fm = FileManager.default

        // 1. Silent option
        items.append(
            AlertSoundCatalogItem(
                uri: "silent",
                label: "Silent",
                category: "silent",
                packId: "silent",
                filePath: nil,
                description: "Visual HUD only · No chime"
            )
        )

        // 2. Shared sound packs: catalog order first, then any other folder
        if let packsRoot = sharedPackRoots.first(where: { Self.isDirectory($0) }) {
            var packNames = catalog.packs.map(\.id).filter { $0 != "silent" }
            let entries = (try? fm.contentsOfDirectory(atPath: packsRoot.path)) ?? []
            for entry in entries.sorted() where entry != "silent" && !entry.hasPrefix(".") && !packNames.contains(entry) {
                if Self.isDirectory(packsRoot.appendingPathComponent(entry)) {
                    packNames.append(entry)
                }
            }

            for packId in packNames {
                let packDir = packsRoot.appendingPathComponent(packId, isDirectory: true)
                let packLabel = Self.readPackLabel(packDir: packDir)
                    ?? catalog.pack(packId)?.label
                    ?? Self.humanize(packId)
                for fileURL in SoundFiles.audioFiles(in: packDir, kinds: kinds) {
                    let stem = fileURL.deletingPathExtension().lastPathComponent
                    items.append(
                        AlertSoundCatalogItem(
                            uri: "pack:\(packId)/\(fileURL.lastPathComponent)",
                            label: "\(packLabel) · \(cueLabel(for: stem))",
                            category: "pack",
                            packId: packId,
                            filePath: fileURL.path,
                            description: "\(packLabel) 48 kHz studio WAV"
                        )
                    )
                }
            }
        }

        // 3. Chime presets this app plays
        if let set = presetSet {
            for preset in set.presets where preset.listed {
                items.append(
                    AlertSoundCatalogItem(
                        uri: preset.uri,
                        label: preset.label,
                        category: "chime",
                        packId: "chime",
                        filePath: nil,
                        description: preset.description
                    )
                )
            }
        }

        // 4. The app's own folders, in the order the app gives them
        var seenPaths = Set<String>()
        for scan in settings.places.scans {
            guard fm.fileExists(atPath: scan.folder.path) else { continue }
            if scan.eachSubfolderIsPack {
                guard let subdirs = try? fm.contentsOfDirectory(
                    at: scan.folder,
                    includingPropertiesForKeys: [.isDirectoryKey],
                    options: [.skipsHiddenFiles]
                ) else {
                    continue
                }
                for subdir in subdirs.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
                    guard Self.isDirectory(subdir) else { continue }
                    let subPackLabel = Self.readPackLabel(packDir: subdir) ?? Self.humanize(subdir.lastPathComponent)
                    for fileURL in SoundFiles.audioFiles(in: subdir, kinds: kinds) {
                        let stdPath = fileURL.standardizedFileURL.path
                        guard seenPaths.insert(stdPath).inserted else { continue }
                        let stem = fileURL.deletingPathExtension().lastPathComponent
                        items.append(
                            AlertSoundCatalogItem(
                                uri: fileURL.standardizedFileURL.absoluteString,
                                label: "\(subPackLabel) · \(Self.humanize(stem))",
                                category: "custom",
                                packId: subdir.lastPathComponent,
                                filePath: stdPath,
                                description: scan.description
                            )
                        )
                    }
                }
            } else {
                for fileURL in SoundFiles.audioFiles(in: scan.folder, kinds: kinds) {
                    let stdPath = fileURL.standardizedFileURL.path
                    guard seenPaths.insert(stdPath).inserted else { continue }
                    let stem = fileURL.deletingPathExtension().lastPathComponent
                    items.append(
                        AlertSoundCatalogItem(
                            uri: fileURL.standardizedFileURL.absoluteString,
                            label: Self.humanize(stem),
                            category: "custom",
                            packId: scan.sourceId,
                            filePath: stdPath,
                            description: scan.description
                        )
                    )
                }
            }
        }

        return items
    }

    public func openUserSoundsFolder() {
        try? FileManager.default.createDirectory(at: settings.places.customFolder, withIntermediateDirectories: true)
        NSWorkspace.shared.open(settings.places.root)
    }

    public func importCustomSoundFile(from sourceURL: URL) -> AlertSoundCatalogItem? {
        let ext = sourceURL.pathExtension.lowercased()
        guard catalog.fileKinds.contains(ext) else { return nil }

        let fm = FileManager.default
        guard fm.fileExists(atPath: sourceURL.path) else { return nil }
        // Validate readable audio before copying
        guard let audioFile = try? AVAudioFile(forReading: sourceURL), audioFile.length > 0 else {
            return nil
        }

        let customDir = settings.places.customFolder
        do {
            try fm.createDirectory(at: customDir, withIntermediateDirectories: true)
        } catch {
            return nil
        }

        let rawStem = sourceURL.deletingPathExtension().lastPathComponent
        let sanitizedStem = Self.sanitizeFilenameStem(rawStem)

        var candidateURL = customDir.appendingPathComponent("\(sanitizedStem).\(ext)")
        var suffix = 2
        while fm.fileExists(atPath: candidateURL.path) {
            candidateURL = customDir.appendingPathComponent("\(sanitizedStem)-\(suffix).\(ext)")
            suffix += 1
        }

        do {
            try fm.copyItem(at: sourceURL, to: candidateURL)
        } catch {
            return nil
        }

        let stdURL = candidateURL.standardizedFileURL
        missingAssetPaths.remove(stdURL.path)

        return AlertSoundCatalogItem(
            uri: stdURL.absoluteString,
            label: Self.humanize(stdURL.deletingPathExtension().lastPathComponent),
            category: "custom",
            packId: "custom",
            filePath: stdURL.path,
            description: "Imported custom sound"
        )
    }

    private func cueLabel(for stem: String) -> String {
        settings.labels[stem] ?? catalog.event(stem)?.label ?? Self.humanize(stem)
    }

    // MARK: - Engine Configuration & Hardware Listeners

    private func installCoreAudioListeners() {
        let systemObj = AudioObjectID(kAudioObjectSystemObject)

        let selectors: [AudioObjectPropertySelector] = [
            kAudioHardwarePropertyDevices,
            kAudioHardwarePropertyDefaultOutputDevice,
        ]

        for selector in selectors {
            var address = AudioObjectPropertyAddress(
                mSelector: selector,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
                Task { @MainActor [weak self] in
                    self?.refreshOutputDevices()
                }
            }
            let status = AudioObjectAddPropertyListenerBlock(systemObj, &address, EngineListenerRegistry.queue, block)
            if status == noErr {
                listenerRegistry.hardwareBlocks.append((systemObj, address, block))
            }
        }
    }

    private func installAliveListener(for deviceID: AudioDeviceID) {
        listenerRegistry.removeAliveListener()
        guard deviceID != kAudioObjectUnknown else { return }

        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDeviceIsAlive,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            Task { @MainActor [weak self] in
                self?.refreshOutputDevices()
            }
        }
        let status = AudioObjectAddPropertyListenerBlock(deviceID, &address, EngineListenerRegistry.queue, block)
        if status == noErr {
            listenerRegistry.aliveBlock = (deviceID, address, block)
        }
    }

    private func installEngineConfigurationObserver() {
        listenerRegistry.configObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: engine,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.handleEngineConfigurationChanged()
            }
        }
    }

    private func handleEngineConfigurationChanged() {
        isGraphConnected = false
        refreshOutputDevices()
        if boundDeviceID != kAudioObjectUnknown {
            rebuildAudioGraph()
        }
    }

    // MARK: - Buffer Helpers

    private func convertBufferToGraphFormat(_ source: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
        let targetFormat = graphFormat

        if source.format.sampleRate == targetFormat.sampleRate,
           source.format.channelCount == targetFormat.channelCount,
           source.format.commonFormat == targetFormat.commonFormat,
           source.format.isInterleaved == targetFormat.isInterleaved
        {
            return source
        }

        guard let converter = AVAudioConverter(from: source.format, to: targetFormat) else {
            return nil
        }

        let ratio = targetFormat.sampleRate / max(1.0, source.format.sampleRate)
        let estimatedFrames = AVAudioFrameCount(ceil(Double(source.frameLength) * ratio)) + 64
        guard let output = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: max(64, estimatedFrames)) else {
            return nil
        }

        converter.reset()
        let oneShot = OneShotAudioConverterInput(source)
        var conversionError: NSError?

        let status = converter.convert(to: output, error: &conversionError) { _, outStatus in
            if let next = oneShot.nextBuffer() {
                outStatus.pointee = .haveData
                return next
            }
            outStatus.pointee = .endOfStream
            return nil
        }

        guard conversionError == nil,
              (status == .haveData || status == .inputRanDry || status == .endOfStream),
              output.frameLength > 0
        else {
            return nil
        }

        return output
    }

    private static func applyEdgeMicroFade(buffer: AVAudioPCMBuffer) {
        guard let channelData = buffer.floatChannelData else { return }
        let frameCount = Int(buffer.frameLength)
        let channels = Int(buffer.format.channelCount)
        let fadeInFrames = min(frameCount / 4, max(1, Int(buffer.format.sampleRate * 0.002))) // 2ms
        let fadeOutFrames = min(frameCount / 4, max(1, Int(buffer.format.sampleRate * 0.006))) // 6ms

        for ch in 0..<channels {
            let ptr = channelData[ch]
            for i in 0..<fadeInFrames {
                ptr[i] *= Float(i) / Float(fadeInFrames)
            }
            for i in 0..<fadeOutFrames {
                let idx = frameCount - 1 - i
                ptr[idx] *= Float(i) / Float(fadeOutFrames)
            }
        }
    }

    private static func copyPCMBuffer(_ source: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
        guard let copy = AVAudioPCMBuffer(pcmFormat: source.format, frameCapacity: source.frameLength) else {
            return nil
        }
        copy.frameLength = source.frameLength
        let srcList = UnsafeMutableAudioBufferListPointer(source.mutableAudioBufferList)
        let dstList = UnsafeMutableAudioBufferListPointer(copy.mutableAudioBufferList)
        guard srcList.count == dstList.count else { return nil }
        for i in 0..<srcList.count {
            guard let srcData = srcList[i].mData, let dstData = dstList[i].mData else { continue }
            let byteCount = min(Int(srcList[i].mDataByteSize), Int(dstList[i].mDataByteSize))
            memcpy(dstData, srcData, byteCount)
            dstList[i].mDataByteSize = UInt32(byteCount)
        }
        return copy
    }

    // MARK: - Low-Level CoreAudio Helpers

    private static func readAllAudioDeviceIDs() -> [AudioDeviceID] {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var dataSize: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &dataSize) == noErr,
              dataSize > 0
        else {
            return []
        }

        let count = Int(dataSize) / MemoryLayout<AudioDeviceID>.size
        var deviceIDs = Array(repeating: AudioDeviceID(kAudioObjectUnknown), count: count)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &dataSize, &deviceIDs) == noErr else {
            return []
        }
        return deviceIDs
    }

    /// While an app listens, macOS makes it a device out of the microphone and the speaker ("CADefaultDeviceAggregate-…"). Nobody picks that one.
    private static func isMadeForThisAppOnly(_ deviceID: AudioDeviceID) -> Bool {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioAggregateDevicePropertyComposition,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var parts: Unmanaged<CFDictionary>?
        var size = UInt32(MemoryLayout<Unmanaged<CFDictionary>?>.size)
        guard AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &parts) == noErr,
              let made = parts?.takeRetainedValue() as? [String: Any] else { return false }
        return (made[kAudioAggregateDeviceIsPrivateKey] as? NSNumber)?.boolValue ?? false
    }

    private static func readDefaultOutputDeviceID() -> AudioDeviceID {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var deviceID = AudioDeviceID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        let status = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            0,
            nil,
            &size,
            &deviceID
        )
        return status == noErr ? deviceID : AudioDeviceID(kAudioObjectUnknown)
    }

    private static func translateUIDToDeviceID(_ uid: String) -> AudioDeviceID {
        var cfUID: CFString = uid as CFString
        var deviceID = AudioDeviceID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyTranslateUIDToDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let status = withUnsafePointer(to: &cfUID) { uidPtr in
            AudioObjectGetPropertyData(
                AudioObjectID(kAudioObjectSystemObject),
                &address,
                UInt32(MemoryLayout<CFString>.size),
                uidPtr,
                &size,
                &deviceID
            )
        }
        return status == noErr ? deviceID : AudioDeviceID(kAudioObjectUnknown)
    }

    private static func isDeviceAlive(_ deviceID: AudioDeviceID) -> Bool {
        guard deviceID != kAudioObjectUnknown else { return false }
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDeviceIsAlive,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var alive: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        let status = AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &alive)
        return status == noErr && alive == 1
    }

    private static func outputChannelCount(for deviceID: AudioDeviceID) -> Int {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreamConfiguration,
            mScope: kAudioObjectPropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        var dataSize: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(deviceID, &address, 0, nil, &dataSize) == noErr,
              dataSize >= MemoryLayout<AudioBufferList>.size
        else {
            return 0
        }

        let rawPtr = UnsafeMutableRawPointer.allocate(
            byteCount: Int(dataSize),
            alignment: MemoryLayout<AudioBufferList>.alignment
        )
        defer { rawPtr.deallocate() }

        guard AudioObjectGetPropertyData(deviceID, &address, 0, nil, &dataSize, rawPtr) == noErr else {
            return 0
        }

        let bufferList = UnsafeMutableAudioBufferListPointer(rawPtr.assumingMemoryBound(to: AudioBufferList.self))
        var channels = 0
        for audioBuffer in bufferList {
            channels += Int(audioBuffer.mNumberChannels)
        }
        return channels
    }

    private static func readStringProperty(_ deviceID: AudioDeviceID, selector: AudioObjectPropertySelector) -> String? {
        var address = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var unmanagedStr: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        let status = AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &unmanagedStr)
        guard status == noErr, let cfStr = unmanagedStr?.takeRetainedValue() else {
            return nil
        }
        return cfStr as String
    }

    private static func readUInt32Property(
        _ deviceID: AudioDeviceID,
        selector: AudioObjectPropertySelector,
        scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal
    ) -> UInt32? {
        var address = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: scope,
            mElement: kAudioObjectPropertyElementMain
        )
        var value: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        let status = AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &value)
        return status == noErr ? value : nil
    }

    private static func classifyDevice(
        deviceID: AudioDeviceID,
        name: String,
        transportType: UInt32
    ) -> (transport: String, isPrivateEarRecommended: Bool, isVirtualBus: Bool, isBuiltInSpeaker: Bool) {
        let lower = name.lowercased()

        // 1. Virtual / Aggregate / Routing buses
        let virtualKeywords = [
            "blackhole", "loopback", "zoomaudio", "loom", "vb-cable",
            "multi-output", "aggregate", "soundflower", "background music", "virtual"
        ]
        if transportType == kAudioDeviceTransportTypeVirtual
            || transportType == kAudioDeviceTransportTypeAggregate
            || virtualKeywords.contains(where: { lower.contains($0) })
        {
            return ("virtual", false, true, false)
        }

        // 2. Bluetooth headphones / AirPods / Beats
        let bluetoothKeywords = ["airpods", "beats", "buds", "earbuds", "bluetooth"]
        if transportType == kAudioDeviceTransportTypeBluetooth
            || transportType == kAudioDeviceTransportTypeBluetoothLE
            || bluetoothKeywords.contains(where: { lower.contains($0) })
        {
            return ("bluetooth", true, false, false)
        }

        // 3. Built-in output: wired headphones ('hdpn') vs internal speakers ('ispk')
        let headphoneKeywords = ["headphone", "headset", "earpods", "earphone", "in-ear", "iem"]
        if transportType == kAudioDeviceTransportTypeBuiltIn {
            let dataSource = readUInt32Property(
                deviceID,
                selector: kAudioDevicePropertyDataSource,
                scope: kAudioObjectPropertyScopeOutput
            )
            let isHeadphonesSource = dataSource == 0x6864_706E // 'hdpn'
            if isHeadphonesSource || headphoneKeywords.contains(where: { lower.contains($0) }) {
                return ("wired_headphones", true, false, false)
            }
            return ("built_in_speakers", false, false, true)
        }

        // 4. Wired USB/DAC headphones
        if headphoneKeywords.contains(where: { lower.contains($0) }) {
            return ("wired_headphones", true, false, false)
        }

        // 5. Fallback speaker-name check
        if lower.contains("macbook") && lower.contains("speaker") {
            return ("built_in_speakers", false, false, true)
        }

        // 6. External DAC / Interface / Monitor audio
        return ("external", false, false, false)
    }

    private static func sortRank(for device: AudioOutputDeviceInfo) -> Int {
        if device.isPrivateEarRecommended { return 0 }
        if device.transport == "external" { return 1 }
        if device.isBuiltInSpeaker { return 2 }
        if device.isVirtualBus { return 3 }
        return 4
    }

    // MARK: - Filesystem & Formatting Helpers

    private static func isDirectory(_ url: URL) -> Bool {
        var isDir: ObjCBool = false
        return FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) && isDir.boolValue
    }

    private static func readPackLabel(packDir: URL) -> String? {
        let manifestURL = packDir.appendingPathComponent("pack.json")
        guard let data = try? Data(contentsOf: manifestURL),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let label = json["label"] as? String,
              !label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else {
            return nil
        }
        return label
    }

    private static func humanize(_ raw: String) -> String {
        let cleaned = raw
            .replacingOccurrences(of: ".", with: " ")
            .replacingOccurrences(of: "_", with: " ")
            .replacingOccurrences(of: "-", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return raw }
        return cleaned
            .split(separator: " ")
            .map { part in
                let s = String(part)
                return s.prefix(1).uppercased() + s.dropFirst()
            }
            .joined(separator: " ")
    }

    private static func sanitizeFilenameStem(_ raw: String) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_"))
        var result = ""
        var prevDash = false
        for scalar in raw.unicodeScalars {
            if allowed.contains(scalar) {
                result.unicodeScalars.append(scalar)
                prevDash = false
            } else if !prevDash {
                result.append("-")
                prevDash = true
            }
        }
        let trimmed = result.trimmingCharacters(in: CharacterSet(charactersIn: "-_"))
        return trimmed.isEmpty ? "custom-sound" : String(trimmed.prefix(64))
    }
}
#endif
