import AppKit
import AVFoundation
import SwiftUI
import UniformTypeIdentifiers
import XdiveClient
import XdiveCore

// MARK: - Subtle Party Presence Pill (`Open / Knock / Lock`, Zero-Clutter, Zero-Truncation)

struct PartyPresencePill: View {
    @ObservedObject var controller: PartyPresenceController
    var compactIconOnly: Bool = false

    @ViewState private var pickerPresented = false
    @ViewState private var hovered = false
    @Environment(\.colorScheme) private var colorScheme

    private var descriptor: PartyModeDescriptor {
        controller.currentDescriptor
    }

    private var tintColor: Color {
        switch controller.effectiveMode {
        case "open": return P.landed
        case "lock": return P.cutaway
        default: return P.ink2
        }
    }

    var body: some View {
        Button {
            pickerPresented.toggle()
        } label: {
            Group {
                if compactIconOnly {
                    Image(systemName: descriptor.symbol)
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(hovered || pickerPresented ? P.ink : tintColor)
                        .frame(width: 24, height: 24)
                        .background(
                            RoundedRectangle(cornerRadius: Theme.Radius.chip, style: .continuous)
                                .fill(hovered || pickerPresented ? P.glassHover : Color.clear)
                        )
                        .contentShape(RoundedRectangle(cornerRadius: Theme.Radius.chip, style: .continuous))
                } else {
                    HStack(spacing: 3.5) {
                        Image(systemName: descriptor.symbol)
                            .font(.system(size: 9.5, weight: .semibold))
                            .foregroundStyle(tintColor)
                        Text(descriptor.plainLabel)
                            .font(.system(size: 10.5, weight: .medium))
                            .foregroundStyle(hovered ? P.ink : P.ink2)
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                    }
                    .padding(.horizontal, 7)
                    .frame(height: 22)
                    .background(
                        RoundedRectangle(cornerRadius: Theme.Radius.chip, style: .continuous)
                            .fill(hovered || pickerPresented ? P.glassHover : P.glassWell)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: Theme.Radius.chip, style: .continuous)
                            .strokeBorder(P.glassBorder, lineWidth: 0.5)
                    )
                    .contentShape(RoundedRectangle(cornerRadius: Theme.Radius.chip, style: .continuous))
                }
            }
        }
        .buttonStyle(TactilePressStyle())
        .fixedSize(horizontal: true, vertical: false)
        .onHover { hovered = $0 }
        .popover(isPresented: $pickerPresented, arrowEdge: .bottom) {
            PartyPresenceHoverContent(controller: controller) {
                pickerPresented = false
            }
        }
        .xdiveTooltip("Screen access: \(descriptor.plainLabel) — \(descriptor.summary)", visibleTriggerLabel: compactIconOnly ? nil : descriptor.plainLabel)
        .accessibilityLabel("Screen access: \(descriptor.plainLabel)")
    }
}

/// Reusable Screen Access mode selector body shared by `PartyPresencePill` and
/// `PopoverView`'s `.screenLookHoverPopover(id: "hand", ...)` hover trigger.
struct PartyPresenceHoverContent: View {
    @ObservedObject var controller: PartyPresenceController
    var onSelectMode: (() -> Void)? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Screen access")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(P.ink3)
                .padding(.horizontal, 8)
                .padding(.top, 2)

            ForEach(controller.availableModes) { item in
                let selected = controller.mode == item.id
                Button {
                    onSelectMode?()
                    Task { await controller.setMode(item.id) }
                } label: {
                    HStack(alignment: .top, spacing: 8) {
                        Image(systemName: item.symbol)
                            .font(.system(size: 11.5, weight: .semibold))
                            .foregroundStyle(selected ? P.canopy : P.ink2)
                            .frame(width: 16)
                            .padding(.top, 2)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(item.plainLabel)
                                .font(.system(size: 12.5, weight: selected ? .semibold : .medium))
                                .foregroundStyle(P.ink)
                            if !item.summary.isEmpty {
                                Text(item.summary)
                                    .font(.system(size: 10.5))
                                    .foregroundStyle(P.ink3)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                        Spacer(minLength: 6)
                        if selected {
                            Image(systemName: "checkmark")
                                .font(.system(size: 10.5, weight: .semibold))
                                .foregroundStyle(P.canopy)
                                .padding(.top, 2)
                        }
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 6)
                    .background(
                        RoundedRectangle(cornerRadius: ScreenLookMetrics.cornerRadius, style: .continuous)
                            .fill(selected ? P.glassWell : Color.clear)
                    )
                    .contentShape(RoundedRectangle(cornerRadius: ScreenLookMetrics.cornerRadius, style: .continuous))
                }
                .buttonStyle(.plain)
            }
        }
        .padding(4)
        .frame(width: 248)
    }
}

// MARK: - Settings Section 1: Profile Triggers (Right-Aligned Controls via Shared Screen Look Primitives)

private struct SoundGesturePresetChip: Identifiable, Hashable {
    let id: String
    let label: String
    let defaultOperation: String
    let isCustom: Bool
}

private enum SoundGestureRecorderBridge {
    static let canonicalCatalogRelativePath = "tools/capture-and-play-live-audio/read-data/sound-gestures.json"

    /// Dynamically loads built-in sound gesture templates from daemon `sound_gesture_list` RPC
    /// (falling back to canonical `read-data/sound-gestures.json` DATA — zero hardcoded preset tables).
    static func loadBuiltinPresets() -> [SoundGesturePresetChip] {
        var result: [SoundGesturePresetChip] = []
        var seen = Set<String>()

        if let data = OpenToolDataLocator.discoverJSON(relativePath: canonicalCatalogRelativePath),
           let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let templates = json["templates"] as? [[String: Any]] {
            for item in templates {
                guard let id = item["id"] as? String, !id.isEmpty, seen.insert(id).inserted else { continue }
                let label = (item["label"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? id.replacingOccurrences(of: "_", with: " ").capitalized
                let action = (item["action"] as? String) ?? ""
                let kind = (item["kind"] as? String) ?? "builtin"
                result.append(SoundGesturePresetChip(id: id, label: label, defaultOperation: action, isCustom: kind != "builtin"))
            }
        }
        return result
    }

    static func loadAllPresets(includeDaemonRPC: Bool = false) -> [SoundGesturePresetChip] {
        var result: [SoundGesturePresetChip] = []
        var seen = Set<String>()

        if includeDaemonRPC,
           let resp = sendControlOp(["op": "sound_gesture_list"]),
           let val = resp["value"] as? [String: Any],
           let templates = val["templates"] as? [[String: Any]] {
            for item in templates {
                guard let id = item["id"] as? String, !id.isEmpty, seen.insert(id).inserted else { continue }
                let label = (item["label"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? id.replacingOccurrences(of: "_", with: " ").capitalized
                let action = (item["action"] as? String) ?? (item["operation"] as? String) ?? ""
                let kind = (item["kind"] as? String) ?? "builtin"
                result.append(SoundGesturePresetChip(id: id, label: label, defaultOperation: action, isCustom: kind != "builtin"))
            }
        }

        if result.isEmpty {
            for chip in loadBuiltinPresets() where seen.insert(chip.id).inserted {
                result.append(chip)
            }
        }

        let path = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".xdive/sound-gestures.json")
        guard let data = try? Data(contentsOf: path),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let templates = json["templates"] as? [[String: Any]] else {
            return result
        }
        for item in templates {
            guard let id = item["id"] as? String, !id.isEmpty, seen.insert(id).inserted else { continue }
            let label = (item["label"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? id.replacingOccurrences(of: "_", with: " ")
            let action = (item["action"] as? String) ?? ""
            result.append(SoundGesturePresetChip(id: id, label: label, defaultOperation: action, isCustom: true))
        }
        return result
    }

    static func isBuiltinID(_ id: String, in presets: [SoundGesturePresetChip]) -> Bool {
        presets.contains(where: { $0.id == id && !$0.isCustom })
    }

    static func slugify(_ raw: String) -> String {
        let lower = raw.lowercased()
        var out = ""
        var prevUnderscore = false
        for ch in lower {
            if ch.isLetter || ch.isNumber {
                out.append(ch)
                prevUnderscore = false
            } else if !prevUnderscore && !out.isEmpty {
                out.append("_")
                prevUnderscore = true
            }
        }
        while out.hasSuffix("_") { out.removeLast() }
        return out
    }

    /// Capture one short 16 kHz mono PCM16 take (~0.95 s) via AVAudioEngine with live RMS feedback.
    static func captureTakePCM16(
        durationSeconds: Double = 0.95,
        onLevel: @escaping @Sendable (Float) -> Void
    ) async -> Data? {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let engine = AVAudioEngine()
                let input = engine.inputNode
                let inputFormat = input.outputFormat(forBus: 0)
                guard inputFormat.sampleRate > 0, inputFormat.channelCount > 0,
                      let targetFormat = AVAudioFormat(
                          commonFormat: .pcmFormatInt16,
                          sampleRate: 16_000,
                          channels: 1,
                          interleaved: true
                      ),
                      let converter = AVAudioConverter(from: inputFormat, to: targetFormat) else {
                    continuation.resume(returning: nil)
                    return
                }

                let lock = NSLock()
                var pcmData = Data()
                input.installTap(onBus: 0, bufferSize: 1024, format: inputFormat) { buffer, _ in
                    let ratio = 16_000.0 / inputFormat.sampleRate
                    let outFrames = AVAudioFrameCount(max(64, Int(ceil(Double(buffer.frameLength) * ratio)) + 32))
                    guard let outBuf = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: outFrames) else { return }
                    var err: NSError?
                    var consumed = false
                    let status = converter.convert(to: outBuf, error: &err) { _, outStatus in
                        if consumed {
                            outStatus.pointee = .noDataNow
                            return nil
                        }
                        consumed = true
                        outStatus.pointee = .haveData
                        return buffer
                    }
                    if status != .error, let ch = outBuf.int16ChannelData?[0], outBuf.frameLength > 0 {
                        let count = Int(outBuf.frameLength)
                        var sumSq: Float = 0
                        for i in 0..<count {
                            let v = Float(ch[i]) / 32768.0
                            sumSq += v * v
                        }
                        let rms = sqrt(sumSq / Float(max(1, count)))
                        onLevel(min(1.0, rms * 5.0))
                        let chunk = Data(bytes: ch, count: count * MemoryLayout<Int16>.size)
                        lock.lock()
                        pcmData.append(chunk)
                        lock.unlock()
                    }
                }

                do {
                    engine.prepare()
                    try engine.start()
                    Thread.sleep(forTimeInterval: durationSeconds)
                    input.removeTap(onBus: 0)
                    engine.stop()
                    onLevel(0)
                    lock.lock()
                    let finalData = pcmData
                    lock.unlock()
                    continuation.resume(returning: finalData.isEmpty ? nil : finalData)
                } catch {
                    input.removeTap(onBus: 0)
                    engine.stop()
                    onLevel(0)
                    continuation.resume(returning: nil)
                }
            }
        }
    }

    /// Send a single JSON-line control op to local `xdive-daemon` Unix socket (`~/.xdive/control-8765.sock`).
    @discardableResult
    static func sendControlOp(_ payload: [String: Any]) -> [String: Any]? {
        let sockPath = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".xdive/control-8765.sock").path
        var req = payload
        let tokenPath = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".xdive/control-8765.token").path
        if let token = try? String(contentsOfFile: tokenPath, encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !token.isEmpty {
            req["token"] = token
        }
        guard var encoded = try? JSONSerialization.data(withJSONObject: req) else { return nil }
        encoded.append(0x0A)

        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        defer { Darwin.close(fd) }

        var tv = timeval(tv_sec: 2, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let pathBytes = Array(sockPath.utf8CString)
        let maxLen = MemoryLayout.size(ofValue: addr.sun_path)
        guard pathBytes.count <= maxLen else { return nil }
        withUnsafeMutablePointer(to: &addr.sun_path) { ptr in
            ptr.withMemoryRebound(to: CChar.self, capacity: maxLen) { dst in
                for i in 0..<pathBytes.count {
                    dst[i] = pathBytes[i]
                }
            }
        }
        let connectRes = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                Darwin.connect(fd, sa, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard connectRes == 0 else { return nil }

        let sent = encoded.withUnsafeBytes { raw -> Int in
            guard let base = raw.baseAddress else { return -1 }
            return Darwin.send(fd, base, encoded.count, 0)
        }
        guard sent == encoded.count else { return nil }

        var respData = Data()
        var buf = [UInt8](repeating: 0, count: 4096)
        while true {
            let n = Darwin.recv(fd, &buf, buf.count, 0)
            if n <= 0 { break }
            respData.append(buf, count: n)
            if buf[..<n].contains(0x0A) { break }
        }
        return (try? JSONSerialization.jsonObject(with: respData) as? [String: Any])
    }
}

struct ProfileTriggersSettingsSection: View {
    @ObservedObject var store: ProfileTriggersStore

    @ViewState private var showingAddForm = false
    @ViewState private var editingID: String? = nil
    @ViewState private var draftLabel = ""
    @ViewState private var draftModality = "voice_phrase"
    @ViewState private var draftKey = ""
    @ViewState private var draftOperation = ""

    @ViewState private var soundPresets: [SoundGesturePresetChip] = SoundGestureRecorderBridge.loadAllPresets()
    @ViewState private var soundRecordTakes = 0
    @ViewState private var soundRecordingNow = false
    @ViewState private var soundCaptureLevel: Float = 0
    @ViewState private var soundRecordStatus = ""

    private let suggestedModalities = ["voice_phrase", "silent_speech", "hand_gesture", "hotkey", "sound"]

    private var isSoundModality: Bool {
        draftModality.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "sound"
    }

    private func resetSoundRecording() {
        soundRecordTakes = 0
        soundRecordingNow = false
        soundCaptureLevel = 0
        soundRecordStatus = ""
    }

    private func recordNextSoundTake() {
        guard !soundRecordingNow else { return }
        let targetID: String = {
            let fromKey = SoundGestureRecorderBridge.slugify(draftKey)
            if !fromKey.isEmpty && !SoundGestureRecorderBridge.isBuiltinID(fromKey, in: soundPresets) {
                return fromKey
            }
            let fromLabel = SoundGestureRecorderBridge.slugify(draftLabel)
            if !fromLabel.isEmpty { return fromLabel }
            return "custom_sound_\(Int(Date().timeIntervalSince1970) % 10_000)"
        }()
        let targetLabel = draftLabel.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? targetID.replacingOccurrences(of: "_", with: " ").capitalized
            : draftLabel.trimmingCharacters(in: .whitespacesAndNewlines)

        let takeNumber = soundRecordTakes + 1
        soundRecordingNow = true
        soundRecordStatus = "Make sound \(takeNumber)/3…"

        Task {
            if takeNumber == 1 {
                _ = await Task.detached(priority: .userInitiated) {
                    SoundGestureRecorderBridge.sendControlOp([
                        "op": "sound_gesture_record_start",
                        "id": targetID,
                        "label": targetLabel,
                        "operation": draftOperation.trimmingCharacters(in: .whitespacesAndNewlines),
                        "required_takes": 3,
                        "sample_rate": 16_000,
                    ])
                }.value
            }

            let captured = await SoundGestureRecorderBridge.captureTakePCM16 { level in
                Task { @MainActor in
                    soundCaptureLevel = level
                }
            }

            guard let pcmData = captured else {
                await MainActor.run {
                    soundRecordingNow = false
                    soundCaptureLevel = 0
                    soundRecordStatus = "Mic unavailable — try again"
                }
                return
            }

            let b64 = pcmData.base64EncodedString()
            let sampleResp = await Task.detached(priority: .userInitiated) {
                SoundGestureRecorderBridge.sendControlOp([
                    "op": "sound_gesture_record_sample",
                    "pcm16_b64": b64,
                    "sample_rate": 16_000,
                ])
            }.value

            if let err = sampleResp?["error"] as? String {
                await MainActor.run {
                    soundRecordingNow = false
                    soundCaptureLevel = 0
                    soundRecordStatus = err
                }
                return
            }

            if takeNumber >= 3 {
                let saveResp = await Task.detached(priority: .userInitiated) {
                    SoundGestureRecorderBridge.sendControlOp([
                        "op": "sound_gesture_record_save",
                        "id": targetID,
                        "label": targetLabel,
                        "operation": draftOperation.trimmingCharacters(in: .whitespacesAndNewlines),
                    ])
                }.value

                await MainActor.run {
                    soundRecordingNow = false
                    soundCaptureLevel = 0
                    soundRecordTakes = 3
                    if draftKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                        || SoundGestureRecorderBridge.isBuiltinID(draftKey, in: soundPresets) {
                        draftKey = targetID
                    }
                    if draftLabel.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        draftLabel = targetLabel
                    }
                    soundPresets = SoundGestureRecorderBridge.loadAllPresets(includeDaemonRPC: true)
                    if let val = saveResp?["value"] as? [String: Any],
                       let score = val["self_consistency"] as? Double {
                        soundRecordStatus = "Saved (\(Int((score * 100).rounded()))% match)"
                    } else {
                        soundRecordStatus = "Saved custom sound"
                    }
                }
            } else {
                await MainActor.run {
                    soundRecordingNow = false
                    soundCaptureLevel = 0
                    soundRecordTakes = takeNumber
                    soundRecordStatus = "Take \(takeNumber)/3 captured — tap again"
                }
            }
        }
    }

    private static func displayTriggerMatchKey(_ raw: String, modality: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        let mod = modality.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if mod == "voice_phrase" || mod == "silent_speech" {
            return "\"\(trimmed)\""
        }
        if trimmed.contains("_") || trimmed.contains(".") || trimmed.contains(":") {
            return MultimodalGazeLabels.actionLabel(for: trimmed)
        }
        return trimmed
    }

    private static func displayTriggerOperation(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        if trimmed.contains(".") {
            return MultimodalGazeLabels.actionLabel(for: trimmed)
        }
        return ScreenLookLabels.triggerOperation(trimmed)
    }

    var body: some View {
        SettingsSection(title: "Triggers") {
            ForEach(store.bindings) { item in
                if editingID == item.id {
                    triggerEditorRow(isNew: false, itemID: item.id)
                } else {
                    ScreenLookSettingsRow(
                        title: item.label,
                        subtitle: "\(ScreenLookLabels.triggerModality(item.modality)) · \(Self.displayTriggerMatchKey(item.match_key, modality: item.modality)) → \(Self.displayTriggerOperation(item.operation))"
                    ) {
                        HStack(spacing: ScreenLookMetrics.actionClusterSpacing) {
                            ScreenLookTactileButton(
                                title: "Edit",
                                variant: .secondary,
                                tooltip: "Edit trigger binding"
                            ) {
                                editingID = item.id
                                draftLabel = item.label
                                draftModality = item.modality
                                draftKey = item.match_key
                                draftOperation = item.operation
                                showingAddForm = false
                                soundPresets = SoundGestureRecorderBridge.loadAllPresets()
                                resetSoundRecording()
                            }

                            if item.custom {
                                ScreenLookTactileButton(
                                    symbol: "trash",
                                    variant: .destructive,
                                    tooltip: "Remove custom trigger",
                                    accessibilityLabelText: "Remove \(item.label)"
                                ) {
                                    store.remove(id: item.id)
                                }
                            }

                            ScreenLookSwitchButton(
                                isOn: Binding(
                                    get: { item.enabled },
                                    set: { store.setEnabled(item.id, enabled: $0) }
                                ),
                                accessibilityLabel: "Enable \(item.label)"
                            )
                        }
                    }
                }
            }

            if showingAddForm {
                triggerEditorRow(isNew: true, itemID: nil)
            } else {
                ScreenLookSettingsRow(
                    title: "Custom trigger",
                    subtitle: "Bind any phrase, gesture, sound, or hotkey to any operation"
                ) {
                    ScreenLookTactileButton(
                        title: "+ Add trigger",
                        variant: .secondary,
                        tooltip: "Add a new custom trigger binding"
                    ) {
                        editingID = nil
                        draftLabel = ""
                        draftModality = "voice_phrase"
                        draftKey = ""
                        draftOperation = ""
                        soundPresets = SoundGestureRecorderBridge.loadAllPresets()
                        resetSoundRecording()
                        withAnimation(Theme.Motion.snappy) {
                            showingAddForm = true
                        }
                    }
                }
            }
        }
    }

    private func triggerEditorRow(isNew: Bool, itemID: String?) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                ScreenLookTextField(placeholder: "Name (e.g. Float bar)", text: $draftLabel)
                ScreenLookTextField(placeholder: "Input (e.g. Voice phrase)", text: $draftModality)
                    .frame(width: 156)
            }
            HStack(spacing: 8) {
                ScreenLookTextField(
                    placeholder: isSoundModality ? "Sound name (e.g. Single snap)" : "When (e.g. Float bar)",
                    text: $draftKey
                )
                ScreenLookTextField(placeholder: "Action (e.g. Float popover)", text: $draftOperation)
            }

            if isSoundModality {
                VStack(alignment: .leading, spacing: 6) {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 5) {
                            ForEach(soundPresets) { preset in
                                let selected = draftKey.trimmingCharacters(in: .whitespacesAndNewlines) == preset.id
                                Button {
                                    draftKey = preset.id
                                    if draftLabel.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                                        draftLabel = preset.label
                                    }
                                    if draftOperation.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                                       !preset.defaultOperation.isEmpty {
                                        draftOperation = preset.defaultOperation
                                    }
                                } label: {
                                    HStack(spacing: 4) {
                                        Image(systemName: preset.isCustom ? "waveform.badge.plus" : "waveform")
                                            .font(.system(size: 9.5, weight: .semibold))
                                        Text(preset.label)
                                            .font(.system(size: 10.5, weight: selected ? .semibold : .medium))
                                            .lineLimit(1)
                                    }
                                    .foregroundStyle(selected ? P.canopy : P.ink2)
                                    .padding(.horizontal, 8)
                                    .frame(height: 22)
                                    .background(
                                        RoundedRectangle(cornerRadius: Theme.Radius.chip, style: .continuous)
                                            .fill(selected ? P.glassHover : P.glassWell)
                                    )
                                    .overlay(
                                        RoundedRectangle(cornerRadius: Theme.Radius.chip, style: .continuous)
                                            .strokeBorder(selected ? P.canopy.opacity(0.45) : P.glassBorder, lineWidth: 0.5)
                                    )
                                }
                                .buttonStyle(.plain)
                                .xdiveTooltip(
                                    preset.defaultOperation.isEmpty
                                        ? "Custom recorded sound: \(preset.label)"
                                        : "\(preset.label) → \(Self.displayTriggerOperation(preset.defaultOperation))"
                                )
                            }
                        }
                    }

                    HStack(spacing: 8) {
                        let recordTitle = soundRecordingNow
                            ? "Listening (\(min(soundRecordTakes + 1, 3))/3)…"
                            : "Record sound (\(min(soundRecordTakes, 3))/3)"
                        ScreenLookTactileButton(
                            title: recordTitle,
                            symbol: soundRecordingNow ? "mic.fill" : "waveform",
                            variant: .secondary,
                            isActive: soundRecordingNow || soundRecordTakes == 3,
                            height: 26,
                            tooltip: "Record 3 short takes of any custom sound (snap, clap, whistle, knock, click)",
                            accessibilityLabelText: recordTitle
                        ) {
                            if soundRecordTakes >= 3 {
                                resetSoundRecording()
                            }
                            recordNextSoundTake()
                        }
                        .disabled(soundRecordingNow)

                        if soundRecordingNow {
                            GeometryReader { geo in
                                ZStack(alignment: .leading) {
                                    Capsule().fill(P.glassWell)
                                    Capsule()
                                        .fill(P.canopy)
                                        .frame(width: max(4, geo.size.width * CGFloat(soundCaptureLevel)))
                                }
                            }
                            .frame(width: 56, height: 6)
                        }

                        if !soundRecordStatus.isEmpty {
                            Text(soundRecordStatus)
                                .font(.system(size: 10.5))
                                .foregroundStyle(soundRecordTakes == 3 ? P.landed : P.ink3)
                                .lineLimit(1)
                        }

                        Spacer(minLength: 4)

                        if soundRecordTakes > 0 && !soundRecordingNow {
                            ScreenLookTactileButton(
                                symbol: "arrow.counterclockwise",
                                variant: .subtle,
                                height: 24,
                                tooltip: "Reset recorded takes",
                                accessibilityLabelText: "Reset sound recording"
                            ) {
                                resetSoundRecording()
                            }
                        }
                    }
                }
            }

            HStack(spacing: 6) {
                ForEach(suggestedModalities, id: \.self) { mod in
                    Button(ScreenLookLabels.triggerModality(mod)) {
                        draftModality = mod
                        if mod == "sound" {
                            soundPresets = SoundGestureRecorderBridge.loadAllPresets()
                        }
                    }
                    .buttonStyle(LinkButton(color: draftModality == mod ? P.canopy : P.ink3))
                }
                Spacer()
                ScreenLookTactileButton(title: "Cancel", variant: .secondary) {
                    showingAddForm = false
                    editingID = nil
                    resetSoundRecording()
                }
                ScreenLookTactileButton(title: isNew ? "Add" : "Save", variant: .primary) {
                    if isNew {
                        store.add(label: draftLabel, modality: draftModality, matchKey: draftKey, operation: draftOperation)
                        showingAddForm = false
                        resetSoundRecording()
                    } else if let itemID, var existing = store.bindings.first(where: { $0.id == itemID }) {
                        existing.label = draftLabel.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? existing.label : draftLabel
                        existing.modality = draftModality.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? existing.modality : draftModality
                        existing.match_key = draftKey.trimmingCharacters(in: .whitespacesAndNewlines)
                        existing.operation = draftOperation.trimmingCharacters(in: .whitespacesAndNewlines)
                        store.update(existing)
                        editingID = nil
                        resetSoundRecording()
                    }
                }
                .disabled(draftKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || draftOperation.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(.horizontal, ScreenLookMetrics.rowHorizontalPadding)
        .padding(.vertical, 10)
    }
}

// MARK: - Settings Section 2: Unified Sound Effects, Chimes & Quiet Schedules (Single Owner)

enum SoundEffectsSettingsActions {
    @MainActor
    @discardableResult
    static func selectPack(_ nextPackID: String, on engine: SoundFeedbackEngine) -> Bool {
        let changed = engine.packID != nextPackID
        engine.packID = nextPackID
        guard changed,
              engine.enabled,
              nextPackID.lowercased() != SoundFeedbackEngine.silentPackID else {
            return false
        }
        let previewEvent = engine.catalogEvents.first?.eventID ?? .coordinatorReply
        return engine.preview(previewEvent)
    }

    static func cleanPlayRuleLabel(_ descriptor: SoundCuePlayRuleDescriptor) -> String {
        switch descriptor.id.lowercased() {
        case "when_chat_closed": return "When chat is closed"
        case "when_chat_open": return "When chat is open"
        case "always": return "Always"
        case "off": return "Off"
        default: return descriptor.label
        }
    }
}

struct ChimesAndSchedulesSettingsSection: View {
    @ObservedObject var store: ChimesAndSchedulesStore
    @ObservedObject var engine: SoundFeedbackEngine = .shared

    @ViewState private var presets: [ChimePresetDescriptor] = ChimeAudioCatalog.loadPresets()
    @ViewState private var generators: [SoundGeneratorDescriptor] = ChimeAudioCatalog.loadGenerators()
    @ViewState private var localSoundFiles: [DiscoveredSoundFile] = ChimeAudioCatalog.discoverLocalSoundFiles()
    @ViewState private var previewingRuleID: String? = nil
    @ViewState private var soundPickerRuleID: String? = nil
    @ViewState private var generatorPromptDraft = ""
    @ViewState private var selectedGeneratorID = "diffusers-audio"

    @ViewState private var showingAddChime = false
    @ViewState private var chimeEventDraft = ""
    @ViewState private var chimeScopeDraft = "*"
    @ViewState private var chimeModeDraft = "preconfigured"
    @ViewState private var chimeAssetDraft = "chime:soft-marimba"

    @ViewState private var showingAddSchedule = false
    @ViewState private var schedLabelDraft = ""
    @ViewState private var schedStartDraft = "22:00"
    @ViewState private var schedEndDraft = "08:00"
    @ViewState private var schedPostureDraft = "dnd"

    private let soundModeOptions: [(String, String)] = [
        ("preconfigured", "Chime"),
        ("custom_file", "File"),
        ("silent", "Silent"),
    ]

    private var packOptions: [ScreenLookDropdownOption<String>] {
        let builtIns = engine.availablePacks.filter(\.isBuiltIn)
        let customPacks = engine.availablePacks.filter { !$0.isBuiltIn }
        var opts = builtIns.map { pack in
            ScreenLookDropdownOption(
                value: pack.id,
                label: pack.label,
                subtitle: pack.description,
                symbol: pack.isSilent ? "speaker.slash" : (pack.id == SoundFeedbackEngine.customPackID ? "folder" : "music.note")
            )
        }
        for (idx, pack) in customPacks.enumerated() {
            opts.append(
                ScreenLookDropdownOption(
                    value: pack.id,
                    label: pack.label,
                    subtitle: pack.description,
                    symbol: "folder.badge.plus",
                    isDividerBefore: idx == 0
                )
            )
        }
        return opts
    }

    private var globalRuleOptions: [ScreenLookDropdownOption<SoundCuePlayRuleID>] {
        engine.catalogPlayRules.map { rule in
            ScreenLookDropdownOption(
                value: rule.ruleID,
                label: SoundEffectsSettingsActions.cleanPlayRuleLabel(rule),
                subtitle: rule.description,
                symbol: rule.symbol
            )
        }
    }

    private func perEventRuleOptions() -> [ScreenLookDropdownOption<SoundCueEventRuleSelection>] {
        let globalDesc = engine.catalogPlayRuleDescriptor(for: engine.globalPlayRule)
        let globalLabel = SoundEffectsSettingsActions.cleanPlayRuleLabel(globalDesc)
        var opts: [ScreenLookDropdownOption<SoundCueEventRuleSelection>] = [
            ScreenLookDropdownOption(
                value: .inheritGlobal,
                label: "Same as above",
                subtitle: "Matches your global Sound Effects setting (\(globalLabel))",
                symbol: "arrow.uturn.backward"
            )
        ]
        for (idx, rule) in engine.catalogPlayRules.enumerated() {
            opts.append(
                ScreenLookDropdownOption(
                    value: .explicit(rule.ruleID),
                    label: SoundEffectsSettingsActions.cleanPlayRuleLabel(rule),
                    subtitle: rule.description,
                    symbol: rule.symbol,
                    isDividerBefore: idx == 0
                )
            )
        }
        return opts
    }

    private func displayAssetLabel(for rule: ChimeRuleItem) -> String {
        if rule.sound_mode == "silent" { return "Silent" }
        if rule.sound_asset.hasPrefix("generate:") {
            return "Generated SFX"
        }
        let canonical = ChimeAudioCatalog.canonicalPresetID(for: rule.sound_asset)
        if let preset = presets.first(where: { $0.id == canonical }) {
            return preset.label
        }
        if rule.sound_asset.contains("/") {
            return URL(fileURLWithPath: rule.sound_asset).lastPathComponent
        }
        return rule.sound_asset.isEmpty ? "Soft Marimba" : rule.sound_asset
    }

    private func previewChime(_ rule: ChimeRuleItem) {
        guard rule.sound_mode != "silent" else { return }
        _ = engine.preview(rule: rule, presets: presets)
        withAnimation(Theme.Motion.snappy) {
            previewingRuleID = rule.id
        }
        let targetID = rule.id
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(650))
            if previewingRuleID == targetID {
                withAnimation(Theme.Motion.snappy) {
                    previewingRuleID = nil
                }
            }
        }
    }

    var body: some View {
        let isMuted = !engine.enabled || engine.packID == SoundFeedbackEngine.silentPackID
        VStack(alignment: .leading, spacing: SettingsMetrics.sectionSpacing) {
            SettingsSection(title: "Sound Effects") {
                SettingsToggleRow(
                    title: "Enable sound effects",
                    help: SettingsHelpCatalog.soundEffects,
                    isOn: $engine.enabled
                )

                SettingsRow(
                    title: "Sound pack",
                    subtitle: "Built-in packs or your own audio files"
                ) {
                    ScreenLookDropdown(
                        selection: Binding(
                            get: { engine.packID },
                            set: { nextPackID in
                                SoundEffectsSettingsActions.selectPack(nextPackID, on: engine)
                            }
                        ),
                        options: packOptions,
                        placeholder: "Crisp Glass",
                        minWidth: 168,
                        maxWidth: 236,
                        popoverMinWidth: 264,
                        accessibilityLabel: "Sound pack"
                    )
                }
                .disabled(!engine.enabled)
                .opacity(engine.enabled ? 1.0 : 0.52)

                ScreenLookSliderRow(
                    title: "Volume",
                    value: $engine.volume,
                    range: 0...1,
                    minLabel: "0%",
                    maxLabel: "100%",
                    valueText: "\(Int((engine.volume * 100).rounded()))%",
                    sliderWidth: 132,
                    accessibilityLabel: "Sound effects volume"
                )
                .disabled(isMuted)
                .opacity(isMuted ? 0.52 : 1.0)

                SettingsRow(
                    title: "When sounds play",
                    subtitle: engine.catalogPlayRuleDescriptor(for: engine.globalPlayRule).description
                ) {
                    ScreenLookDropdown(
                        selection: $engine.globalPlayRule,
                        options: globalRuleOptions,
                        placeholder: "When chat is closed",
                        minWidth: 176,
                        maxWidth: 236,
                        popoverMinWidth: 264,
                        accessibilityLabel: "When sound effects play"
                    )
                }
                .disabled(isMuted)
                .opacity(isMuted ? 0.52 : 1.0)

                ForEach(engine.catalogEvents) { eventDesc in
                    soundCueEventRow(for: eventDesc, muted: isMuted)
                }

                SettingsRow(
                    title: "Custom sounds folder",
                    subtitle: "Drop your own audio files here"
                ) {
                    HStack(spacing: ScreenLookMetrics.actionClusterSpacing) {
                        ScreenLookTactileButton(
                            title: "Rescan",
                            symbol: "arrow.clockwise",
                            variant: .secondary,
                            tooltip: "Reload custom packs and audio files"
                        ) {
                            engine.refreshAvailablePacks()
                            engine.preloadActivePack()
                            localSoundFiles = ChimeAudioCatalog.discoverLocalSoundFiles()
                        }
                        ScreenLookTactileButton(
                            title: "Open folder",
                            symbol: "folder",
                            variant: .secondary,
                            tooltip: "Open your custom sounds folder in Finder"
                        ) {
                            engine.openUserSoundsFolder()
                        }
                    }
                }
            }
            .onAppear {
                engine.refreshAvailablePacks()
            }

            SettingsSection(title: "Actor & custom event chimes") {
                ForEach(store.chimes) { rule in
                    let isSilent = rule.sound_mode == "silent"
                    let isPlaying = previewingRuleID == rule.id
                    let scopeLabel = rule.actor_scope == "*" ? "All actors" : rule.actor_scope
                    let assetLabel = displayAssetLabel(for: rule)

                    ScreenLookSettingsRow(
                        title: ScreenLookLabels.chimeEvent(rule.event_kind),
                        subtitle: "\(scopeLabel) · \(assetLabel)"
                    ) {
                        HStack(spacing: ScreenLookMetrics.actionClusterSpacing) {
                            ScreenLookTactileButton(
                                symbol: isPlaying ? "speaker.wave.2.fill" : "play.fill",
                                variant: .subtle,
                                isActive: isPlaying,
                                tooltip: isSilent ? "Muted — switch to Chime or File to preview" : "Play \(assetLabel)",
                                accessibilityLabelText: "Preview \(rule.event_kind) chime"
                            ) {
                                previewChime(rule)
                            }
                            .disabled(isSilent)

                            SettingsSegmentedControl(
                                selection: Binding(
                                    get: { rule.sound_mode },
                                    set: { nextMode in
                                        var updated = rule
                                        updated.sound_mode = nextMode
                                        if nextMode == "silent" {
                                            updated.sound_asset = ""
                                        } else if nextMode == "preconfigured", updated.sound_asset.isEmpty {
                                            updated.sound_asset = "chime:soft-marimba"
                                        }
                                        store.updateChime(updated)
                                    }
                                ),
                                options: soundModeOptions,
                                accessibilityLabel: "Chime mode for \(rule.event_kind)"
                            )
                            .frame(width: 168)

                            if !isSilent {
                                ScreenLookTactileButton(
                                    symbol: rule.sound_mode == "custom_file" ? "folder" : "music.note.list",
                                    variant: .secondary,
                                    isActive: soundPickerRuleID == rule.id,
                                    tooltip: "Choose chime, local sound file, or generate sound effect",
                                    accessibilityLabelText: "Choose sound for \(rule.event_kind)"
                                ) {
                                    localSoundFiles = ChimeAudioCatalog.discoverLocalSoundFiles()
                                    generatorPromptDraft = ""
                                    soundPickerRuleID = (soundPickerRuleID == rule.id) ? nil : rule.id
                                }
                                .popover(
                                    isPresented: Binding(
                                        get: { soundPickerRuleID == rule.id },
                                        set: { if !$0 && soundPickerRuleID == rule.id { soundPickerRuleID = nil } }
                                    ),
                                    arrowEdge: .bottom
                                ) {
                                    soundLibraryPopover(for: rule)
                                }
                            }

                            ScreenLookSwitchButton(
                                isOn: Binding(
                                    get: { rule.enabled },
                                    set: { on in
                                        var updated = rule
                                        updated.enabled = on
                                        store.updateChime(updated)
                                    }
                                ),
                                accessibilityLabel: "Enable \(rule.event_kind) chime"
                            )
                        }
                    }
                }

                if showingAddChime {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack(spacing: 8) {
                            ScreenLookTextField(placeholder: "Event (e.g. Build failed)", text: $chimeEventDraft)
                            ScreenLookTextField(placeholder: "Actor scope (* = all)", text: $chimeScopeDraft)
                                .frame(width: 136)
                        }
                        HStack(spacing: 8) {
                            ScreenLookDropdown(
                                selection: $chimeAssetDraft,
                                options: presets.map {
                                    ScreenLookDropdownOption(value: $0.id, label: $0.label, subtitle: $0.description, symbol: "bell")
                                },
                                placeholder: "Select chime",
                                minWidth: 160,
                                maxWidth: 220,
                                accessibilityLabel: "Chime preset"
                            )
                            ScreenLookTactileButton(title: "File…", symbol: "folder", variant: .secondary, tooltip: "Pick a local audio file") {
                                pickAudioFile { path in
                                    chimeModeDraft = "custom_file"
                                    chimeAssetDraft = path
                                }
                            }
                            Spacer()
                            ScreenLookTactileButton(title: "Cancel", variant: .secondary) {
                                showingAddChime = false
                            }
                            ScreenLookTactileButton(title: "Add", variant: .primary) {
                                store.addChime(
                                    eventKind: chimeEventDraft,
                                    actorScope: chimeScopeDraft,
                                    soundMode: chimeModeDraft,
                                    soundAsset: chimeAssetDraft
                                )
                                chimeEventDraft = ""
                                showingAddChime = false
                            }
                            .disabled(chimeEventDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        }
                    }
                    .padding(.horizontal, ScreenLookMetrics.rowHorizontalPadding)
                    .padding(.vertical, 10)
                } else {
                    ScreenLookSettingsRow(
                        title: "Custom event chime",
                        subtitle: "Play a chime, your own audio file, or a generated sound effect"
                    ) {
                        ScreenLookTactileButton(
                            title: "+ Add chime",
                            variant: .secondary,
                            tooltip: "Add a new event chime rule"
                        ) {
                            chimeEventDraft = ""
                            chimeScopeDraft = "*"
                            chimeModeDraft = "preconfigured"
                            chimeAssetDraft = presets.first?.id ?? "chime:soft-marimba"
                            withAnimation(Theme.Motion.snappy) { showingAddChime = true }
                        }
                    }
                }
            }

            SettingsSection(title: "Quiet schedules") {
                ForEach(store.schedules) { sched in
                    ScreenLookSettingsRow(
                        title: sched.label,
                        subtitle: "\(sched.start_hhmm)–\(sched.end_hhmm) · \(ScreenLookLabels.scheduleDays(sched.days)) · \(ScreenLookLabels.schedulePosture(sched.posture))"
                    ) {
                        HStack(spacing: ScreenLookMetrics.actionClusterSpacing) {
                            ScreenLookTactileButton(
                                symbol: "trash",
                                variant: .destructive,
                                tooltip: "Remove schedule window",
                                accessibilityLabelText: "Remove \(sched.label)"
                            ) {
                                store.removeSchedule(id: sched.id)
                            }

                            ScreenLookSwitchButton(
                                isOn: Binding(
                                    get: { sched.enabled },
                                    set: { on in
                                        var updated = sched
                                        updated.enabled = on
                                        store.updateSchedule(updated)
                                    }
                                ),
                                accessibilityLabel: "Enable \(sched.label)"
                            )
                        }
                    }
                }

                if showingAddSchedule {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack(spacing: 8) {
                            ScreenLookTextField(placeholder: "Window name (e.g. Out of office)", text: $schedLabelDraft)
                            ScreenLookTextField(placeholder: "Mode (Do Not Disturb)", text: $schedPostureDraft)
                                .frame(width: 132)
                        }
                        HStack(spacing: 8) {
                            ScreenLookTextField(placeholder: "Start (22:00)", text: $schedStartDraft)
                                .frame(width: 96)
                            Text("to")
                                .font(T.caption)
                                .foregroundStyle(P.ink3)
                            ScreenLookTextField(placeholder: "End (08:00)", text: $schedEndDraft)
                                .frame(width: 96)
                            Spacer()
                            ScreenLookTactileButton(title: "Cancel", variant: .secondary) {
                                showingAddSchedule = false
                            }
                            ScreenLookTactileButton(title: "Add", variant: .primary) {
                                store.addSchedule(
                                    label: schedLabelDraft,
                                    days: ["mon", "tue", "wed", "thu", "fri"],
                                    startHHMM: schedStartDraft,
                                    endHHMM: schedEndDraft,
                                    posture: schedPostureDraft
                                )
                                schedLabelDraft = ""
                                showingAddSchedule = false
                            }
                            .disabled(schedLabelDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        }
                    }
                    .padding(.horizontal, ScreenLookMetrics.rowHorizontalPadding)
                    .padding(.vertical, 10)
                } else {
                    ScreenLookSettingsRow(
                        title: "Do Not Disturb & Out of Office",
                        subtitle: "Automatically mute chimes and route drops to inbox"
                    ) {
                        ScreenLookTactileButton(
                            title: "+ Add schedule",
                            variant: .secondary,
                            tooltip: "Add a quiet hours or out-of-office schedule"
                        ) {
                            schedLabelDraft = ""
                            schedStartDraft = "22:00"
                            schedEndDraft = "08:00"
                            schedPostureDraft = "dnd"
                            withAnimation(Theme.Motion.snappy) { showingAddSchedule = true }
                        }
                    }
                }
            }
        }
    }

    private func soundLibraryPopover(for rule: ChimeRuleItem) -> some View {
        let canonical = ChimeAudioCatalog.canonicalPresetID(for: rule.sound_asset)
        return VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Sound library")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(P.ink)
                Spacer()
                ScreenLookTactileButton(title: "Browse file…", symbol: "folder", variant: .secondary, height: 24) {
                    soundPickerRuleID = nil
                    pickAudioFile { path in
                        var updated = rule
                        updated.sound_mode = "custom_file"
                        updated.sound_asset = path
                        store.updateChime(updated)
                        previewChime(updated)
                    }
                }
            }

            ScrollView(.vertical, showsIndicators: true) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Built-in chimes")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(P.ink3)
                        .padding(.horizontal, 6)

                    ForEach(presets) { preset in
                        let selected = rule.sound_mode == "preconfigured" && canonical == preset.id
                        HStack(spacing: 6) {
                            Button {
                                var updated = rule
                                updated.sound_mode = "preconfigured"
                                updated.sound_asset = preset.id
                                store.updateChime(updated)
                                previewChime(updated)
                            } label: {
                                HStack(spacing: 8) {
                                    VStack(alignment: .leading, spacing: 1) {
                                        Text(preset.label)
                                            .font(.system(size: 12, weight: selected ? .semibold : .medium))
                                            .foregroundStyle(P.ink)
                                        if !preset.description.isEmpty {
                                            Text(preset.description)
                                                .font(.system(size: 10))
                                                .foregroundStyle(P.ink3)
                                                .lineLimit(1)
                                        }
                                    }
                                    Spacer(minLength: 6)
                                    if selected {
                                        Image(systemName: "checkmark")
                                            .font(.system(size: 10, weight: .semibold))
                                            .foregroundStyle(P.canopy)
                                    }
                                }
                                .padding(.horizontal, 8)
                                .padding(.vertical, 5)
                                .background(
                                    RoundedRectangle(cornerRadius: ScreenLookMetrics.nestedCornerRadius, style: .continuous)
                                        .fill(selected ? P.glassWell : Color.clear)
                                )
                                .contentShape(RoundedRectangle(cornerRadius: ScreenLookMetrics.nestedCornerRadius, style: .continuous))
                            }
                            .buttonStyle(.plain)

                            ScreenLookTactileButton(symbol: "play.fill", variant: .subtle, height: 24, accessibilityLabelText: "Preview \(preset.label)") {
                                _ = engine.playProceduralPreset(preset)
                            }
                        }
                    }

                    if !localSoundFiles.isEmpty {
                        Text("Local audio files")
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundStyle(P.ink3)
                            .padding(.horizontal, 6)
                            .padding(.top, 6)

                        ForEach(localSoundFiles.prefix(8)) { file in
                            let selected = rule.sound_mode == "custom_file" && rule.sound_asset == file.path
                            HStack(spacing: 6) {
                                Button {
                                    var updated = rule
                                    updated.sound_mode = "custom_file"
                                    updated.sound_asset = file.path
                                    store.updateChime(updated)
                                    _ = engine.playFile(atPath: file.path)
                                } label: {
                                    HStack(spacing: 6) {
                                        Image(systemName: "waveform")
                                            .font(.system(size: 10.5))
                                            .foregroundStyle(P.ink2)
                                        VStack(alignment: .leading, spacing: 1) {
                                            Text(file.name)
                                                .font(.system(size: 12, weight: selected ? .semibold : .medium))
                                                .foregroundStyle(P.ink)
                                                .lineLimit(1)
                                            Text(file.source)
                                                .font(.system(size: 10))
                                                .foregroundStyle(P.ink3)
                                        }
                                        Spacer()
                                        if selected {
                                            Image(systemName: "checkmark")
                                                .font(.system(size: 10, weight: .semibold))
                                                .foregroundStyle(P.canopy)
                                        }
                                    }
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 5)
                                    .background(
                                        RoundedRectangle(cornerRadius: ScreenLookMetrics.nestedCornerRadius, style: .continuous)
                                            .fill(selected ? P.glassWell : Color.clear)
                                    )
                                }
                                .buttonStyle(.plain)

                                ScreenLookTactileButton(symbol: "play.fill", variant: .subtle, height: 24, accessibilityLabelText: "Preview \(file.name)") {
                                    _ = engine.playFile(atPath: file.path)
                                }
                            }
                        }
                    }
                }
            }
            .frame(maxHeight: 210)

            Rectangle()
                .fill(P.hairline)
                .frame(height: 0.5)

            VStack(alignment: .leading, spacing: 6) {
                Text("Generate sound effect")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(P.ink3)
                HStack(spacing: 6) {
                    ScreenLookTextField(
                        placeholder: "Describe a sound (e.g. crisp bamboo tap)",
                        text: $generatorPromptDraft,
                        height: 28
                    )
                    ScreenLookTactileButton(title: "Bind", symbol: "sparkles", variant: .primary, height: 28) {
                        let prompt = generatorPromptDraft.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard !prompt.isEmpty else { return }
                        let encoded = prompt.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? prompt
                        let engine = generators.first(where: { $0.id == selectedGeneratorID })?.id ?? "diffusers-audio"
                        var updated = rule
                        updated.sound_mode = "preconfigured"
                        updated.sound_asset = "generate:\(engine)?prompt=\(encoded)"
                        store.updateChime(updated)
                        soundPickerRuleID = nil
                    }
                    .disabled(generatorPromptDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
        .padding(12)
        .frame(width: 312)
    }

    @ViewBuilder
    private func soundCueEventRow(for eventDesc: SoundCueEventDescriptor, muted: Bool) -> some View {
        let event = eventDesc.eventID
        let source = engine.resolveSource(for: event)
        let hasCustomFile = engine.customEventFiles[event.rawValue] != nil
        let hasOverride = engine.hasCustomOverride(for: event)
        ScreenLookSettingsRow(
            title: eventDesc.label,
            subtitle: hasCustomFile ? source.displayLabel : nil,
            preventTitleTruncation: true
        ) {
            HStack(spacing: ScreenLookMetrics.actionClusterSpacing) {
                ScreenLookDropdown(
                    selection: Binding(
                        get: { engine.ruleSelection(for: event) },
                        set: { engine.setRuleSelection($0, for: event) }
                    ),
                    options: perEventRuleOptions(),
                    placeholder: "Same as above",
                    minWidth: 144,
                    maxWidth: 176,
                    popoverMinWidth: 264,
                    accessibilityLabel: "\(eventDesc.label) play rule"
                )
                .disabled(muted)

                ScreenLookTactileButton(
                    symbol: "play.fill",
                    variant: .secondary,
                    tooltip: "Preview \(eventDesc.label.lowercased())",
                    accessibilityLabelText: "Test \(eventDesc.label)"
                ) {
                    _ = engine.preview(event)
                }
                .disabled(engine.packID == SoundFeedbackEngine.silentPackID && !hasCustomFile)

                ScreenLookTactileButton(
                    title: "Choose file",
                    variant: .secondary,
                    tooltip: "Pick an audio file for \(eventDesc.label.lowercased())"
                ) {
                    chooseCustomAudioFile(for: eventDesc)
                }

                if hasOverride {
                    ScreenLookTactileButton(
                        title: "Reset",
                        variant: .secondary,
                        tooltip: "Reset to pack sound and global play rule for \(eventDesc.label.lowercased())"
                    ) {
                        engine.resetEvent(event)
                    }
                }
            }
        }
        .opacity(muted ? 0.56 : 1.0)
    }

    private func chooseCustomAudioFile(for eventDesc: SoundCueEventDescriptor) {
        let panel = NSOpenPanel()
        panel.title = "Choose Sound for \(eventDesc.label)"
        panel.prompt = "Choose Sound"
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        panel.allowedContentTypes = [
            .wav,
            .mp3,
            .aiff,
            .mpeg4Audio,
            UTType(filenameExtension: "caf") ?? .audio,
        ]
        if panel.runModal() == .OK, let url = panel.url {
            engine.setCustomFile(url, for: eventDesc.eventID)
            _ = engine.preview(eventDesc.eventID)
        }
    }

    private func pickAudioFile(completion: @escaping (String) -> Void) {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [.audio]
        if panel.runModal() == .OK, let path = panel.url?.path {
            completion(path)
        }
    }
}

// MARK: - Settings Section 3: Tool Permissions (Auto-Approve Rules) & Clarified Spend Caps

struct PermissionsAndSpendSettingsSection: View {
    @ObservedObject var store: PermissionsAndSpendStore

    @ViewState private var showingAddRule = false
    @ViewState private var ruleActorDraft = "*"
    @ViewState private var ruleToolDraft = ""
    @ViewState private var ruleLabelDraft = ""
    @ViewState private var ruleDecisionDraft = ToolGateRuleItem.decisionAsk

    private let decisionOptions: [(String, String)] = [
        (ToolGateRuleItem.decisionAuto, "Auto"),
        (ToolGateRuleItem.decisionAsk, "Ask"),
        (ToolGateRuleItem.decisionOff, "Off"),
    ]

    private var autoApproveCount: Int {
        store.rules.filter { $0.decision == ToolGateRuleItem.decisionAuto }.count
    }

    private var askCount: Int {
        store.rules.filter { $0.decision == ToolGateRuleItem.decisionAsk }.count
    }

    private var offCount: Int {
        store.rules.filter { $0.decision == ToolGateRuleItem.decisionOff }.count
    }

    private var allReadOnlyAutoApproved: Bool {
        store.rules
            .filter { $0.tool_id == "files_read" || $0.tool_id == "screen_drop" }
            .allSatisfy { $0.decision == ToolGateRuleItem.decisionAuto }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: SettingsMetrics.sectionSpacing) {
            SettingsSection(title: "Auto-approve & tool rules") {
                ScreenLookSettingsRow(
                    title: "Auto-approve safe read-only actions",
                    subtitle: "\(autoApproveCount) auto · \(askCount) ask first · \(offCount) off"
                ) {
                    ScreenLookSwitchButton(
                        isOn: Binding(
                            get: { allReadOnlyAutoApproved },
                            set: { on in
                                let decision = on ? ToolGateRuleItem.decisionAuto : ToolGateRuleItem.decisionAsk
                                for rule in store.rules where rule.tool_id == "files_read" || rule.tool_id == "screen_drop" {
                                    store.setDecision(ruleID: rule.id, decision: decision)
                                }
                            }
                        ),
                        accessibilityLabel: "Auto-approve safe read-only actions"
                    )
                }

                ForEach(store.rules) { rule in
                    ScreenLookSettingsRow(
                        title: rule.label,
                        subtitle: rule.actor_scope == "*"
                            ? "\(ScreenLookLabels.toolCategory(rule.tool_id)) · All actors"
                            : "\(ScreenLookLabels.toolCategory(rule.tool_id)) · \(rule.actor_scope)"
                    ) {
                        HStack(spacing: ScreenLookMetrics.actionClusterSpacing) {
                            SettingsSegmentedControl(
                                selection: Binding(
                                    get: { rule.decision },
                                    set: { store.setDecision(ruleID: rule.id, decision: $0) }
                                ),
                                options: decisionOptions,
                                accessibilityLabel: "\(rule.label) permission"
                            )
                            .frame(width: 180)

                            ScreenLookTactileButton(
                                symbol: "trash",
                                variant: .destructive,
                                tooltip: "Remove permission rule",
                                accessibilityLabelText: "Remove \(rule.label)"
                            ) {
                                store.removeRule(id: rule.id)
                            }
                        }
                    }
                }

                if showingAddRule {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack(spacing: 8) {
                            ScreenLookTextField(placeholder: "Actor (* = all)", text: $ruleActorDraft)
                                .frame(width: 120)
                            ScreenLookTextField(placeholder: "Tool name (e.g. Terminal)", text: $ruleToolDraft)
                            ScreenLookTextField(placeholder: "Label", text: $ruleLabelDraft)
                        }
                        HStack(spacing: 8) {
                            SettingsSegmentedControl(
                                selection: $ruleDecisionDraft,
                                options: decisionOptions,
                                accessibilityLabel: "Permission for new rule"
                            )
                            .frame(width: 180)
                            Spacer()
                            ScreenLookTactileButton(title: "Cancel", variant: .secondary) {
                                showingAddRule = false
                            }
                            ScreenLookTactileButton(title: "Add", variant: .primary) {
                                store.addRule(
                                    actorScope: ruleActorDraft,
                                    toolID: ruleToolDraft,
                                    label: ruleLabelDraft,
                                    decision: ruleDecisionDraft
                                )
                                ruleToolDraft = ""
                                ruleLabelDraft = ""
                                showingAddRule = false
                            }
                            .disabled(ruleToolDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        }
                    }
                    .padding(.horizontal, ScreenLookMetrics.rowHorizontalPadding)
                    .padding(.vertical, 10)
                } else {
                    ScreenLookSettingsRow(
                        title: "Custom rule",
                        subtitle: "Set Auto, Ask, or Off for any actor and tool"
                    ) {
                        ScreenLookTactileButton(
                            title: "+ Add rule",
                            variant: .secondary,
                            tooltip: "Add a custom 3-state permission rule"
                        ) {
                            ruleActorDraft = "*"
                            ruleToolDraft = ""
                            ruleLabelDraft = ""
                            ruleDecisionDraft = ToolGateRuleItem.decisionAsk
                            withAnimation(Theme.Motion.snappy) { showingAddRule = true }
                        }
                    }
                }
            }

            SettingsSection(title: "Spend caps") {
                ScreenLookSettingsRow(
                    title: "Pause before spending",
                    subtitle: "Pause before an AI spends your money on paid API calls or web purchases"
                ) {
                    ScreenLookSwitchButton(
                        isOn: Binding(
                            get: { store.spendCaps.enabled },
                            set: { store.setSpendCapsEnabled($0) }
                        ),
                        accessibilityLabel: "Enable spend caps"
                    )
                }

                spendRow(
                    title: "Daily limit",
                    subtitle: "Resets every day",
                    value: store.spendCaps.daily_usd
                ) { next in
                    store.updateSpendCaps(daily: next, weekly: store.spendCaps.weekly_usd, monthly: store.spendCaps.monthly_usd)
                }
                spendRow(
                    title: "Weekly limit",
                    subtitle: "Resets every Monday",
                    value: store.spendCaps.weekly_usd
                ) { next in
                    store.updateSpendCaps(daily: store.spendCaps.daily_usd, weekly: next, monthly: store.spendCaps.monthly_usd)
                }
                spendRow(
                    title: "Monthly limit",
                    subtitle: "Resets on the 1st of each month",
                    value: store.spendCaps.monthly_usd
                ) { next in
                    store.updateSpendCaps(daily: store.spendCaps.daily_usd, weekly: store.spendCaps.weekly_usd, monthly: next)
                }
            }
        }
    }

    private func spendRow(title: String, subtitle: String, value: Double, onCommit: @escaping (Double) -> Void) -> some View {
        ScreenLookSettingsRow(title: title, subtitle: subtitle) {
            ScreenLookNumericField(
                title: title,
                value: Binding(
                    get: { value },
                    set: { onCommit(max(0, $0)) }
                ),
                prefix: "$",
                suffix: store.spendCaps.currency,
                fieldWidth: 72,
                accessibilityLabel: title
            )
            .disabled(!store.spendCaps.enabled)
        }
        .opacity(store.spendCaps.enabled ? 1.0 : 0.55)
    }
}
