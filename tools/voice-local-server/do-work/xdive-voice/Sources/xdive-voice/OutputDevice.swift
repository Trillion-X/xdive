import AVFoundation
import AudioToolbox
import CoreAudio
import Foundation

/// Shared by live PCM playback and the bundled voice. Only the engine's own output unit is writable.
enum OutputDevice {
    static var defaultID: UInt32? { readValue(system, address(kAudioHardwarePropertyDefaultOutputDevice), UInt32(0)) }
    static func route(_ engine: AVAudioEngine) -> [String: Any]? {
        guard let id = currentDevice(engine) else { return nil }
        return deviceInfo(id, defaultID: defaultID)
    }

    static func permits(_ route: [String: Any]?, target: String?, allowVirtual: Bool) -> Bool {
        guard let route, route["alive"] as? Bool == true,
              let actualUID = route["device_uid"] as? String, !actualUID.isEmpty,
              target == nil || actualUID == target else { return false }
        return allowVirtual || route["is_virtual"] as? Bool == false
    }

    /// Whether a line that has played on `uid`, perhaps in somebody's ear, may go on here: on that device while it still is one,
    /// or on one that surely is in an ear. Never in the room.
    static func keepsPrivacy(_ route: [String: Any], of uid: String?) -> Bool {
        uid == nil || route["sink_class"] as? String == "physical_personal"
            || (route["device_uid"] as? String == uid && route["may_be_private"] as? Bool == true)
    }

    private static let system = AudioObjectID(kAudioObjectSystemObject)
    private static let global = kAudioObjectPropertyScopeGlobal
    private static let output = kAudioDevicePropertyScopeOutput

    private static func address(_ selector: UInt32, _ scope: UInt32 = global, _ element: UInt32 = 0) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: element)
    }

    private static func readValue<T>(_ id: UInt32, _ property: AudioObjectPropertyAddress, _ initial: T) -> T? {
        var p = property, value = initial, size = UInt32(MemoryLayout<T>.size)
        let status = withUnsafeMutablePointer(to: &value) {
            AudioObjectGetPropertyData(id, &p, 0, nil, &size, $0)
        }
        return status == noErr && size == MemoryLayout<T>.size ? value : nil
    }

    private static func label(_ id: UInt32, _ selector: UInt32) -> String? {
        guard let ref = readValue(id, address(selector), Optional<Unmanaged<CFString>>.none) ?? nil else { return nil }
        return ref.takeRetainedValue() as String
    }

    static func translate(_ uid: String) -> UInt32? {
        var p = address(kAudioHardwarePropertyTranslateUIDToDevice)
        var id: UInt32 = 0, size: UInt32 = 4
        let string = uid as CFString
        var ref = Unmanaged.passUnretained(string)
        let status = withExtendedLifetime(string) {
            withUnsafePointer(to: &ref) { AudioObjectGetPropertyData(system, &p, UInt32(MemoryLayout<Unmanaged<CFString>>.size), $0, &size, &id) }
        }
        return status == noErr && id != 0 ? id : nil
    }

    private static func propertyBytes<T>(_ id: UInt32, _ property: AudioObjectPropertyAddress, _ decode: (UnsafeMutableRawPointer, Int) -> T) -> T? {
        var p = property, size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(id, &p, 0, nil, &size) == noErr, size > 0 else { return nil }
        let bytes = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: 8)
        defer { bytes.deallocate() }
        guard AudioObjectGetPropertyData(id, &p, 0, nil, &size, bytes) == noErr else { return nil }
        return decode(bytes, Int(size))
    }

    static func deviceInfo(_ id: UInt32, defaultID: UInt32?) -> [String: Any]? {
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

    static func listOutputDevices(_ defaultID: UInt32?) -> [[String: Any]] {
        let ids = propertyBytes(system, address(kAudioHardwarePropertyDevices)) { bytes, size in
            Array(UnsafeBufferPointer(start: bytes.bindMemory(to: UInt32.self, capacity: size / 4), count: size / 4))
        } ?? []
        return ids.compactMap { deviceInfo($0, defaultID: defaultID) }
    }

    static func currentDevice(_ engine: AVAudioEngine, bind: UInt32? = nil) -> UInt32? {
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
