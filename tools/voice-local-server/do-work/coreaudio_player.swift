// Persistent NDJSON player. Only the serial control queue owns the graph and emits events.
import AVFoundation
import AudioToolbox
import CoreAudio
import Foundation

typealias JSON = [String: Any]
private let system = AudioObjectID(kAudioObjectSystemObject)
private let global = kAudioObjectPropertyScopeGlobal
private let output = kAudioDevicePropertyScopeOutput

private func address(_ selector: UInt32, _ scope: UInt32 = global, _ element: UInt32 = 0) -> AudioObjectPropertyAddress {
    AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: element)
}

private func readValue<T>(_ id: UInt32, _ property: AudioObjectPropertyAddress, _ initial: T) -> T? {
    var p = property, value = initial, size = UInt32(MemoryLayout<T>.size)
    let status = withUnsafeMutablePointer(to: &value) {
        AudioObjectGetPropertyData(id, &p, 0, nil, &size, $0)
    }
    return status == noErr && size == MemoryLayout<T>.size ? value : nil
}

private func label(_ id: UInt32, _ selector: UInt32) -> String? {
    guard let ref = readValue(id, address(selector), Optional<Unmanaged<CFString>>.none) ?? nil else { return nil }
    return ref.takeRetainedValue() as String
}

private func translate(_ uid: String) -> UInt32? {
    var p = address(kAudioHardwarePropertyTranslateUIDToDevice)
    var id: UInt32 = 0, size: UInt32 = 4
    let string = uid as CFString
    var ref = Unmanaged.passUnretained(string)
    let status = withExtendedLifetime(string) {
        withUnsafePointer(to: &ref) { AudioObjectGetPropertyData(system, &p, UInt32(MemoryLayout<Unmanaged<CFString>>.size), $0, &size, &id) }
    }
    return status == noErr && id != 0 ? id : nil
}

private func propertyBytes<T>(_ id: UInt32, _ property: AudioObjectPropertyAddress, _ decode: (UnsafeMutableRawPointer, Int) -> T) -> T? {
    var p = property, size: UInt32 = 0
    guard AudioObjectGetPropertyDataSize(id, &p, 0, nil, &size) == noErr, size > 0 else { return nil }
    let bytes = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: 8)
    defer { bytes.deallocate() }
    guard AudioObjectGetPropertyData(id, &p, 0, nil, &size, bytes) == noErr else { return nil }
    return decode(bytes, Int(size))
}

private func deviceInfo(_ id: UInt32, defaultID: UInt32?) -> JSON? {
    let channels = propertyBytes(id, address(kAudioDevicePropertyStreamConfiguration, output)) { bytes, _ in
        UnsafeMutableAudioBufferListPointer(bytes.assumingMemoryBound(to: AudioBufferList.self))
            .reduce(UInt32(0)) { $0 + $1.mNumberChannels }
    } ?? 0
    guard channels > 0, let uid = label(id, kAudioDevicePropertyDeviceUID) else { return nil }
    let raw = readValue(id, address(kAudioDevicePropertyTransportType), UInt32(0)) ?? 0
    let transport = withUnsafeBytes(of: raw.bigEndian) { String(bytes: $0, encoding: .ascii) } ?? "unkn"
    let kinds = ["bltn":"builtin", "blue":"bluetooth", "blea":"bluetooth_le", "usb ":"usb",
                 "virt":"virtual", "hdmi":"hdmi", "dprt":"displayport", "airp":"airplay",
                 "grup":"aggregate", "agg ":"aggregate"]
    let kind = kinds[transport.lowercased()] ?? transport.trimmingCharacters(in: .whitespaces)
    let source = readValue(id, address(kAudioDevicePropertyDataSource, output), UInt32(0))
    let personal = source == 0x6864706e // 'hdpn' positive headphone evidence; unknown Bluetooth stays shared
    let sink = kind == "virtual" ? "virtual_capture" : kind == "aggregate" ? "aggregate" :
        personal ? "physical_personal" : "physical_shared"
    // macOS cannot tell a Bluetooth or USB headset from a speaker, so only what surely fills the room is not private.
    let room = ["builtin", "hdmi", "displayport", "airplay", "virtual", "aggregate"].contains(kind)
    func integer(_ selector: UInt32, _ scope: UInt32 = global, _ channel: UInt32 = 0) -> UInt32? {
        readValue(id, address(selector, scope, channel), UInt32(0))
    }
    func scalar(_ selector: UInt32, _ channel: UInt32 = 0) -> Float? {
        guard let v = readValue(id, address(selector, output, channel), Float(0)), v.isFinite else { return nil }
        return v
    }
    let channelMutes = (1...channels).compactMap { integer(kAudioDevicePropertyMute, output, $0) }
    let muted: Bool? = integer(kAudioDevicePropertyMute, output).map { $0 != 0 } ??
        (channelMutes.count == Int(channels) ? channelMutes.allSatisfy { $0 != 0 } : nil)
    let volume = scalar(kAudioHardwareServiceDeviceProperty_VirtualMainVolume) ??
        scalar(kAudioDevicePropertyVolumeScalar) ?? (1...channels).compactMap { scalar(kAudioDevicePropertyVolumeScalar, $0) }.max()
    let rate = readValue(id, address(kAudioDevicePropertyNominalSampleRate), Double(0)) ?? 0
    let latency = integer(kAudioDevicePropertyLatency, output) ?? 0
    let safety = integer(kAudioDevicePropertySafetyOffset, output) ?? 0
    let buffer = integer(kAudioDevicePropertyBufferFrameSize) ?? 0
    let stream = propertyBytes(id, address(kAudioDevicePropertyStreams, output)) { bytes, count in
        count >= 4 ? bytes.load(as: UInt32.self) : 0
    }
    let streamLatency = stream.flatMap { readValue($0, address(kAudioStreamPropertyLatency), UInt32(0)) } ?? 0
    let frames = [latency, safety, buffer, streamLatency].reduce(0.0) { $0 + Double($1) }
    return ["device_id": id, "device_uid": uid, "device_name": label(id, kAudioObjectPropertyName) ?? uid,
            "transport": transport, "route_kind": kind, "sink_class": sink, "is_default": id == defaultID,
            "data_source": personal ? "headphones" as Any : NSNull(), "may_be_private": personal || !room,
            "alive": (integer(kAudioDevicePropertyDeviceIsAlive) ?? 0) != 0,
            "system_muted": muted.map { $0 as Any } ?? NSNull(),
            "system_volume": volume.map { $0 as Any } ?? NSNull(), "sample_rate_hz": rate.isFinite ? rate : 0,
            "channel_count": channels, "is_virtual": kind == "virtual", "device_latency_frames": latency,
            "safety_offset_frames": safety, "buffer_frames": buffer, "stream_latency_frames": streamLatency,
            "output_latency_ms": rate > 0 && rate.isFinite ? (frames * 100000 / rate).rounded() / 100 : NSNull() as Any]
}

private func listOutputDevices(_ defaultID: UInt32?) -> [JSON] {
    let ids = propertyBytes(system, address(kAudioHardwarePropertyDevices)) { bytes, size in
        Array(UnsafeBufferPointer(start: bytes.bindMemory(to: UInt32.self, capacity: size / 4), count: size / 4))
    } ?? []
    return ids.compactMap { deviceInfo($0, defaultID: defaultID) }
}

/// Whether a line that has played on `uid`, perhaps in somebody's ear, may go on here: on that device while it still is one,
/// or on one that surely is in an ear. Never in the room.
private func keepsPrivacy(_ route: JSON, of uid: String?) -> Bool {
    uid == nil || route["sink_class"] as? String == "physical_personal"
        || (route["device_uid"] as? String == uid && route["may_be_private"] as? Bool == true)
}

final class CoreAudioPlayerService: @unchecked Sendable {
    private let queue = DispatchQueue(label: "xdive.player")
    private let halQueue = DispatchQueue(label: "xdive.hal")
    private static func argument(_ name: String) -> String? {
        CommandLine.arguments.dropFirst().drop(while: { $0 != name }).dropFirst().first
    }
    private let session = argument("--session") ?? UUID().uuidString
    private let rebuildLimit = min(3, max(0, argument("--max-rebuilds").flatMap(Int.init) ?? 3))
    private let overlapMs = min(1000, max(1, argument("--overlap-ms").flatMap(Int.init) ?? 80))
    private var seq = 0, revision = 0
    private var devices: [JSON] = []
    private var defaultID: UInt32? { readValue(system, address(kAudioHardwarePropertyDefaultOutputDevice), UInt32(0)) }
    private var preferred = argument("--target-uid"), target: String?
    /// The device in somebody's ear, as far as macOS can tell, that this line has played on.
    private var privateUID: String?
    private var explicitlyPinned = false
    private var privateOutput = false
    private var watched: [UInt32: [AudioObjectPropertyAddress]] = [:]
    private lazy var listener: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
        self?.queue.async { [weak self] in self?.changed() }
    }

    private func watch(_ id: UInt32, _ properties: [AudioObjectPropertyAddress]) {
        watched[id] = properties.filter { property in
            var p = property
            return AudioObjectHasProperty(id, &p) && AudioObjectAddPropertyListenerBlock(id, &p, halQueue, listener) == noErr
        }
    }

    private func refresh() {
        devices = listOutputDevices(defaultID)
        revision += 1
        let ids = Set(devices.compactMap { $0["device_id"] as? UInt32 })
        for id in Array(watched.keys) where id != system && !ids.contains(id) {
            for var p in watched.removeValue(forKey: id) ?? [] {
                AudioObjectRemovePropertyListenerBlock(id, &p, halQueue, listener)
            }
        }
        for device in devices {
            guard let id = device["device_id"] as? UInt32, watched[id] == nil else { continue }
            var props = [address(kAudioDevicePropertyDeviceIsAlive), address(kAudioDevicePropertyNominalSampleRate),
                         address(kAudioDevicePropertyDataSource, output),
                         address(kAudioHardwareServiceDeviceProperty_VirtualMainVolume, output)]
            for channel in 0...(device["channel_count"] as? UInt32 ?? 0) {
                props += [address(kAudioDevicePropertyMute, output, channel), address(kAudioDevicePropertyVolumeScalar, output, channel)]
            }
            watch(id, props)
        }
    }

    private func selected(_ uid: String?) -> JSON? {
        devices.first { d in uid.map { d["device_uid"] as? String == $0 } ?? (d["is_default"] as? Bool == true) }
    }

    private func emit(_ event: String, _ fields: JSON = [:], rid: Any? = nil, inventory: Bool = false) {
        seq += 1
        var msg: JSON = ["v": 2, "session": session, "seq": seq, "revision": revision, "event": event]
        msg["rid"] = rid
        if inventory {
            msg["devices"] = devices
            msg["default_uid"] = selected(nil)?["device_uid"] ?? NSNull()
            let route = active == nil ? selected(preferred) : verifiedRoute()
            msg["output_route"] = route ?? NSNull() as Any
            msg["output_latency_ms"] = route?["output_latency_ms"] ?? NSNull()
        }
        msg.merge(fields) { _, value in value }
        if var data = try? JSONSerialization.data(withJSONObject: msg, options: [.sortedKeys]) {
            data.append(10)
            FileHandle.standardOutput.write(data)
        }
    }

    private final class Graph {
        let engine = AVAudioEngine()
        let player = AVAudioPlayerNode()
        let louder = AVAudioUnitEffect(audioComponentDescription: AudioComponentDescription(
            componentType: kAudioUnitType_Effect, componentSubType: kAudioUnitSubType_PeakLimiter,
            componentManufacturer: kAudioUnitManufacturer_Apple, componentFlags: 0, componentFlagsMask: 0))
        var observer: NSObjectProtocol?
        let uid: String
        let format: AVAudioFormat
        init(uid: String, format: AVAudioFormat) {
            self.uid = uid
            self.format = format
            engine.attach(player)
            engine.attach(louder)
        }
        deinit {
            if let observer { NotificationCenter.default.removeObserver(observer) }
            engine.stop()
        }

        func currentDevice(bind: UInt32? = nil) -> UInt32? {
            var actual: UInt32 = 0
            func access(_ unit: AudioUnit?) {
                guard let unit else { return }
                var size: UInt32 = 4
                if var id = bind {
                    guard AudioUnitSetProperty(unit, kAudioOutputUnitProperty_CurrentDevice,
                                               kAudioUnitScope_Global, 0, &id, size) == noErr else { return }
                }
                if AudioUnitGetProperty(unit, kAudioOutputUnitProperty_CurrentDevice,
                                        kAudioUnitScope_Global, 0, &actual, &size) != noErr { actual = 0 }
            }
            #if compiler(>=6.4)
            if #available(macOS 27, *) { engine.outputNode.withAudioUnit { access($0) } }
            else { access(engine.outputNode.audioUnit) }
            #else
            access(engine.outputNode.audioUnit)
            #endif
            return actual == 0 ? nil : actual
        }
    }

    private var graph: Graph?
    private var active: Int?, playRid: Any?, file: AVAudioFile?
    private var held = false, listening = false
    private var volume: Float = 1, requestVolume: Float = 1, minVolume: Float = 1
    private var token = 0, rebuilds = 0
    private var base: Int64 = 0, rendered: Int64 = 0, silenced: Int64 = 0
    private var silent = false
    private var timer: DispatchSourceTimer?
    private var lastProgress = DispatchTime.now()
    private var expected: Int64 { file?.length ?? 0 }
    private var rate: Double { file?.processingFormat.sampleRate ?? 1 }

    private func applyGain() {
        guard let graph else { return }
        graph.player.volume = volume  // macOS applies it in the mixer, so after the limiter: half of it is half as loud
        // Voice loudness compensation and the extra 4 dB during echo cancellation.
        let gain: Float = 9 + (listening ? 4 : 0)
        func setGain(_ unit: AudioUnit?) {
            if let unit { AudioUnitSetParameter(unit, kLimiterParam_PreGain, kAudioUnitScope_Global, 0, gain, 0) }
        }
        #if compiler(>=6.4)
        if #available(macOS 27, *) { graph.louder.withAudioUnit { setGain($0) } }
        else { setGain(graph.louder.audioUnit) }
        #else
        setGain(graph.louder.audioUnit)
        #endif
        graph.engine.mainMixerNode.outputVolume = 0.89
    }

    private func permitsVirtual(_ route: JSON) -> Bool {
        route["is_virtual"] as? Bool == false || explicitlyPinned
            || (!privateOutput && route["is_default"] as? Bool == true)
    }

    private func verifiedRoute() -> JSON? {
        guard let graph, let id = graph.currentDevice(), let route = deviceInfo(id, defaultID: defaultID),
              route["device_uid"] as? String == graph.uid, route["alive"] as? Bool == true,
              target.map({ $0 == graph.uid }) ?? (route["is_default"] as? Bool == true),
              permitsVirtual(route),
              keepsPrivacy(route, of: privateUID) else { return nil }
        return route
    }

    /// Rendered sound nobody can hear, because the device itself is muted or all the way down, is counted apart.
    private func see(_ route: JSON) {
        silent = route["system_muted"] as? Bool == true || route["system_volume"] as? Float == 0
        if route["may_be_private"] as? Bool == true { privateUID = graph?.uid }
    }

    private func changed() {
        refresh()
        if active != nil, graph != nil {
            sample()
            if let route = verifiedRoute() { see(route) } else { recover() }
        }
        emit("devices_changed", inventory: true)
        emit("route_changed", inventory: true)
    }

    private func sample() {
        guard let player = graph?.player, let time = player.lastRenderTime,
              let position = player.playerTime(forNodeTime: time), position.isSampleTimeValid, position.sampleRate > 0 else { return }
        let through = min(expected, base + Int64(Double(position.sampleTime) * rate / position.sampleRate))
        if through > rendered {
            if silent { silenced += through - rendered }
            rendered = through
            lastProgress = .now()
        }
    }

    private func invalidate() {
        token += 1
        timer?.cancel()
        timer = nil
        graph?.player.stop()
        graph?.player.reset()
    }

    private func finish(_ reason: String? = nil, _ code: String? = nil, _ error: String? = nil, route: JSON? = nil) {
        guard let id = active else { return }
        if reason == "user_stop" { sample() }
        let actual = route ?? verifiedRoute()
        invalidate()
        let lowestVolume = min(requestVolume, minVolume)
        let mutedNow = actual?["system_muted"] as? Bool
        let sysVol = actual?["system_volume"] as? Float
        let effective: Any
        if actual == nil || mutedNow == true || lowestVolume <= 0 {
            effective = Float(0)
        } else if let sysVol {
            effective = lowestVolume * sysVol
        } else {
            effective = NSNull()
        }
        emit("done", ["id": id, "stopped": reason == "user_stop", "interrupted_by": reason as Any,
                      "error": error as Any, "error_code": code as Any, "expected_frames": expected,
                      "rendered_frames": rendered, "silenced_frames": silenced, "expected_duration_ms": Double(expected) * 1000 / rate,
                      "rendered_duration_ms": Double(rendered) * 1000 / rate,
                      "rendered_ratio": expected > 0 ? Double(rendered) / Double(expected) : 0,
                      "route_changed_mid_utterance": rebuilds > 0, "request_volume": requestVolume,
                      "effective_volume": effective, "output_route": actual as Any,
                      "output_latency_ms": actual?["output_latency_ms"] ?? NSNull()], rid: playRid)
        active = nil
        file = nil
        playRid = nil
    }

    private func unavailable(_ code: String? = nil) {
        graph = nil
        if rebuilds > 0 && rebuilds < rebuildLimit { recover(); return }
        finish("device_disconnect", code ?? (target == nil ? "output_unavailable" : "target_unavailable"),
               code == nil ? "Could not verify the requested output device" : "The headphones went away, and the rest is not for the room")
    }

    private func recover() {
        guard active != nil else { return }
        invalidate()
        graph = nil
        guard rebuilds < rebuildLimit else { unavailable(); return }
        rebuilds += 1
        base = max(base, rendered - Int64(ceil(rate * Double(overlapMs) / 1000)))
        let current = token
        // Allow HAL to publish the replacement route. Never advance source time during this wait.
        queue.asyncAfter(deadline: .now() + .milliseconds(100)) { [weak self] in
            guard let self, self.token == current else { return }
            self.schedule()
        }
    }

    private func startPlayer(_ player: AVAudioPlayerNode) -> Bool {
        do {
            #if compiler(>=6.4)
            if #available(macOS 27, *) { try player.playAudio() }
            else { player.play() }
            #else
            player.play()
            #endif
            return true
        } catch {
            recover()
            return false
        }
    }

    private func schedule() {
        guard let id = active, let file else { return }
        let dev = target == nil ? defaultID : target.flatMap(translate)
        guard let dev, let info = deviceInfo(dev, defaultID: defaultID), info["alive"] as? Bool == true,
              let uid = info["device_uid"] as? String, target == nil || target == uid else { unavailable(); return }
        guard permitsVirtual(info) else {
            finish(nil, "virtual_unpinned", "Choose a physical output or explicitly select the virtual device")
            return
        }
        guard keepsPrivacy(info, of: privateUID) else { unavailable("private_output_lost"); return }
        if graph?.uid != uid || graph?.format != file.processingFormat ||
            graph?.engine.isRunning != true || graph?.currentDevice() != dev {
            graph = nil
            let g = Graph(uid: uid, format: file.processingFormat)
            graph = g
            guard g.currentDevice(bind: target == nil ? nil : dev) == dev, verifiedRoute() != nil else { unavailable(); return }
            do {
                #if compiler(>=6.4)
                if #available(macOS 27, *) {
                    try g.engine.connectNode(g.player, to: g.louder, format: g.format)
                    try g.engine.connectNode(g.louder, to: g.engine.mainMixerNode, format: g.format)
                } else {
                    g.engine.connect(g.player, to: g.louder, format: g.format)
                    g.engine.connect(g.louder, to: g.engine.mainMixerNode, format: g.format)
                }
                #else
                g.engine.connect(g.player, to: g.louder, format: g.format)
                g.engine.connect(g.louder, to: g.engine.mainMixerNode, format: g.format)
                #endif
                g.engine.prepare()
                try g.engine.start()
            } catch {
                if target != nil || rebuilds > 0 { unavailable() }
                else { finish("error", "engine_start_failed", error.localizedDescription) }
                return
            }
            g.observer = NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange,
                object: g.engine, queue: nil) { [weak self, weak g] _ in
                self?.queue.async { [weak self, weak g] in
                    guard let self, let g, self.graph === g else { return }
                    if self.active == nil { self.graph = nil }
                    else if !g.engine.isRunning { self.recover() }
                    self.changed()
                }
            }
        }
        guard let g = graph, let route = verifiedRoute() else { unavailable(); return }
        see(route)
        applyGain()
        token += 1
        let current = token
        let count = UInt32(clamping: expected - base)
        guard count > 0 else { finish("error", "empty_audio", "No audio frames"); return }
        g.player.scheduleSegment(file, startingFrame: base, frameCount: count, at: nil,
                                 completionCallbackType: .dataPlayedBack) { [weak self] type in
            self?.queue.async { [weak self] in
                guard let self, self.token == current, self.active == id else { return }
                self.sample()
                let end = self.base + Int64(count)
                guard type == .dataPlayedBack, self.graph?.engine.isRunning == true,
                      self.rendered + Int64(ceil(self.rate * 0.02)) >= end,
                      let actual = self.verifiedRoute() else { self.recover(); return }
                if self.silent { self.silenced += end - self.rendered }
                self.rendered = end
                if end < self.expected {
                    self.invalidate()
                    self.base = end
                    self.schedule()
                } else { self.finish(route: actual) }
            }
        }
        lastProgress = .now()
        let clock = DispatchSource.makeTimerSource(queue: queue)
        timer = clock
        clock.schedule(deadline: .now(), repeating: .milliseconds(5))
        clock.setEventHandler { [weak self] in
            guard let self, self.token == current, !self.held else { return }
            self.sample()
            if self.graph?.engine.isRunning != true || DispatchTime.now() > self.lastProgress + .seconds(4) { self.recover() }
        }
        clock.resume()
        // The output can change while the graph is being prepared or scheduled.
        guard verifiedRoute() != nil else { recover(); return }
        if !held && !startPlayer(g.player) { return }
        emit("started", ["id": id, "output_route": route, "output_latency_ms": route["output_latency_ms"] ?? NSNull()], rid: playRid)
    }

    private func handle(_ msg: JSON) {
        let rid = msg["rid"]
        switch msg["op"] as? String {
        case "devices", "latency", "route":
            refresh()
            if msg["op"] as? String == "route" {
                let uid = msg["target_uid"] as? String
                guard msg["target_uid"] is NSNull || (uid != nil && selected(uid)?["alive"] as? Bool == true) else {
                    emit("error", ["error_code": "target_unavailable", "error": "Output device unavailable"], rid: rid)
                    return
                }
                preferred = uid
                if active == nil && target != uid { graph = nil }
            }
            let op = msg["op"] as? String
            emit(op == "latency" ? "latency" : "ack", rid: rid, inventory: true)
        case "play":
            guard let id = msg["id"] as? Int, let path = msg["file"] as? String,
                  msg["target_uid"] == nil || msg["target_uid"] is NSNull || msg["target_uid"] is String,
                  msg["private_uid"] == nil || msg["private_uid"] is NSNull || msg["private_uid"] is String else {
                emit("error", ["error": "Invalid play command"], rid: rid); return
            }
            finish("user_stop")
            let uid = msg["target_uid"] == nil ? preferred : msg["target_uid"] as? String
            if target != uid { graph = nil }
            target = uid
            explicitlyPinned = uid != nil && msg["user_pinned"] as? Bool == true
            privateOutput = msg["private_output"] as? Bool == true
            active = id
            playRid = rid
            base = 0
            rendered = 0
            silenced = 0
            rebuilds = 0
            privateUID = msg["private_uid"] as? String
            listening = msg["while_listening"] as? Bool ?? false
            volume = (msg["volume"] as? NSNumber)?.floatValue ?? 1
            requestVolume = volume
            minVolume = volume
            do {
                file = try AVAudioFile(forReading: URL(fileURLWithPath: path))
                schedule()
            } catch { finish("error", "file_error", error.localizedDescription) }
        case "volume":
            volume = (msg["volume"] as? NSNumber)?.floatValue ?? 1
            if active != nil { minVolume = min(minVolume, volume) }
            applyGain()
            emit("ack", rid: rid)
        case "hold":
            held = true
            if active != nil { graph?.player.pause() }
            emit("held", ["held": true], rid: rid)
        case "resume":
            held = false
            lastProgress = .now()
            if active != nil, let graph, !graph.player.isPlaying {
                if graph.engine.isRunning && verifiedRoute() != nil { _ = startPlayer(graph.player) } else { recover() }
            }
            emit("resumed", ["held": false], rid: rid)
        case "stop", "quit":
            held = false
            finish("user_stop")
            emit("stopped", rid: rid)
        default: emit("error", ["error": "Unknown command"], rid: rid)
        }
    }

    func run() {
        queue.sync {
            watch(system, [address(kAudioHardwarePropertyDevices), address(kAudioHardwarePropertyDefaultOutputDevice)])
            refresh()
            emit("ready", inventory: true)
        }
        while let line = readLine() {
            guard let msg = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? JSON else {
                queue.sync { emit("error", ["error": "Invalid JSON"]) }
                continue
            }
            queue.sync { handle(msg) }
            if msg["op"] as? String == "quit" { break }
        }
        queue.sync { finish("user_stop"); graph = nil }
    }
}

CoreAudioPlayerService().run()
