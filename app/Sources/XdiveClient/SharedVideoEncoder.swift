import CoreVideo
import Foundation
import VideoToolbox
@preconcurrency import WebRTC

/// Makes the pictures of a screen small enough to send, once for everybody who gets them. The Mac's own video chip does it, one
/// encoder for a screen at a size, however many people look.
///
/// WebRTC gives every person an encoder of their own (`Seat`). They all sit at the same `Table`: whoever brings a picture first has it
/// encoded, and everybody gets it, also those whose own connection left that one out. Each picture says only what changed since the
/// one before it, so nobody may miss one.
///
/// - **While something moves, the pace comes first.** A picture is as large as the line carries until the next one. When that isn't
///   enough, some are left out, so the line is never more than a moment behind.
/// - **When it stands still, it gets sharp.** The same picture comes again and again then, and each time it is made better, until
///   nobody sees a difference to the real one.
///
/// Whose program reads neither of the chip's two formats gets one of WebRTC's own encoders.
public final class SharedVideoEncoder: NSObject, RTCVideoEncoderFactory, @unchecked Sendable {
    /// Which screen a picture is of. Whoever hands a picture to WebRTC writes it on it, and keeps the last one until the next is there.
    public static func mark(_ picture: CVPixelBuffer, screen: String) {
        CVBufferSetAttachment(picture, screenKey as CFString, screen as CFString, .shouldNotPropagate)
        // ScreenCaptureKit gives the dots as bright as they are on the screen, and says they are meant for a television. Then the chip
        // would change every one of them, and friends would see the middle tones too light.
        CVBufferSetAttachment(picture, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_sRGB, .shouldPropagate)
    }

    private static let screenKey = "ai.xdive.screen"

    enum Codec: String, CaseIterable {
        case hevc = "H265", h264 = "H264"

        var type: CMVideoCodecType { self == .hevc ? kCMVideoCodecType_HEVC : kCMVideoCodecType_H264 }

        /// As it is written in an offer. The level is the one for a screen of 3840 pixels, 120 times a second.
        var info: RTCVideoCodecInfo {
            switch self {
            case .hevc: .init(name: rawValue, parameters: ["profile-id": "1", "tier-flag": "0", "level-id": "156", "tx-mode": "SRST"])
            case .h264: .init(name: rawValue, parameters: ["profile-level-id": "640c34", "level-asymmetry-allowed": "1", "packetization-mode": "1"])
            }
        }
    }

    /// What this Mac's chip makes. Nothing, on a Mac that is only a program on another one.
    private static let made: [Codec] = {
        var list: CFArray?
        VTCopyVideoEncoderList(nil, &list)
        let chips = (list as? [[CFString: Any]] ?? []).filter { $0[kVTVideoEncoderList_IsHardwareAccelerated] as? Bool == true }
        let types = chips.compactMap { $0[kVTVideoEncoderList_CodecType] as? CMVideoCodecType }
        return Codec.allCases.filter { types.contains($0.type) }
    }()

    /// Asking the chip takes a tenth of a second the first time. A room does it beside everything else, before anybody comes.
    static func getReady() { _ = made }

    /// Whether the chip makes this kind of picture.
    static func makes(_ codec: String) -> Bool { made.contains { $0.rawValue == codec } }

    private let others = RTCDefaultVideoEncoderFactory()

    public func supportedCodecs() -> [RTCVideoCodecInfo] { Self.made.map(\.info) + others.supportedCodecs().filter { !Self.makes($0.name) } }

    public func createEncoder(_ info: RTCVideoCodecInfo) -> (any RTCVideoEncoder)? {
        guard Self.makes(info.name), let codec = Codec(rawValue: info.name) else { return others.createEncoder(info) }
        return Seat(self, codec, pace: Self.pace(codec, info.parameters))
    }

    /// So many pictures a second their program reads at most, from what it said about itself. 120 of a whole screen are more than most
    /// decoders promise. All that read these two formats read 60.
    static func pace(_ codec: Codec, _ says: [String: String]) -> Int { codec == .hevc && says["level-id"].flatMap(Int.init) ?? 0 >= 156 ? 120 : 60 }

    // MARK: Tables

    fileprivate struct Kind: Hashable {
        var screen: String, codec: Codec, width: Int32, height: Int32
        /// People whose line carries much less than the others' sit apart, so nobody sees worse pictures for them.
        var slowness = 0
        /// At most so many pictures a second.
        var pace = 120
        /// So many kbit are enough for all that moves on it.
        var enough: Int { Int(width) * Int(height) / 800 }
    }

    fileprivate let queue = DispatchQueue(label: "ai.xdive.shared-video-encoder", qos: .userInteractive)
    private var tables: [Kind: Table] = [:]

    /// On `queue`.
    fileprivate func table(_ kind: Kind) -> Table {
        if let table = tables[kind] { return table }
        let table = Table(kind, queue) { [weak self] in self?.tables[kind] = nil }
        tables[kind] = table
        return table
    }

    /// On `queue`: everybody who gets this screen at this size, wherever they sit.
    fileprivate func seats(like kind: Kind) -> [Seat] {
        tables.values.filter { ($0.kind.screen, $0.kind.codec, $0.kind.width, $0.kind.height) == (kind.screen, kind.codec, kind.width, kind.height) }.flatMap(\.seats)
    }

    /// 0 when a line carries about as much as the fastest one, 1 for less than 40 % of that, 2 for less than 16 %. Who moved once
    /// needs a clear reason to move back.
    static func slowness(_ kbit: Int, among all: [Int], enough: Int, was: Int) -> Int {
        let share = Double(kbit) / Double(max(min(all.max() ?? 0, enough), kbit, 1))
        return [0.4, 0.16].enumerated().count { share < $1 * ($0 < was ? 1.75 : 1) }
    }

    /// 1: the picture goes in its full size. 2: half as wide and high. On a line that carries very little, a smaller picture that
    /// moves is worth more than a large one that doesn't. Who went smaller once needs a clear reason to go back.
    static func shrink(_ kbit: Int, dots: Int, was: Int) -> Int {
        1 + [5000, 20_000].enumerated().count { kbit < dots / $1 * ($0 < was - 1 ? 3 : 2) / 2 }
    }

    fileprivate static func screen(of picture: CVPixelBuffer) -> String {
        CVBufferCopyAttachment(picture, screenKey as CFString, nil) as? String ?? ""
    }
}

// MARK: - One person's encoder

extension SharedVideoEncoder {
    /// What WebRTC takes for this person's own encoder.
    final class Seat: NSObject, RTCVideoEncoder, @unchecked Sendable {
        private let all: SharedVideoEncoder
        fileprivate let codec: Codec
        private let pace: Int
        /// Held while a picture is handed over, so none comes after `release`.
        private let handing = NSLock()
        private var callback: RTCVideoEncoderCallback?

        // A slow WebRTC callback can stop the whole encoder queue before Table's in-flight limit.
        // Keep just one unencoded picture per seat. The callback itself holds `handing`, so use a separate lock.
        private struct Input {
            let pixels: CVPixelBuffer
            let stamp: UInt32
            let at: Int64
            var isKey: Bool
            let changed: Bool
        }
        private let inputLock = NSLock()
        private var pending: Input?
        private var generation = 0
        private var accepting = true

        // The rest is only touched on the encoder's queue.
        private var isOpen = true
        fileprivate var kbit = 0
        fileprivate var needsKey = true
        /// A key picture is on its way to them until then. They ask again and again as long as it isn't there.
        private var keyIsThere: Int64 = 0
        /// The size WebRTC wants it in. The chip makes the picture smaller by itself.
        private var size = (width: Int32(0), height: Int32(0)), shrink = 1
        private var table: Table?
        /// WebRTC counts time in its own way, for each person from another start.
        private var clock: (stamp: UInt32, at: Int64)?
        private var screen: String?
        fileprivate var asked = 0.0

        init(_ all: SharedVideoEncoder, _ codec: Codec, pace: Int) { (self.all, self.codec, self.pace) = (all, codec, pace) }

        func setCallback(_ callback: RTCVideoEncoderCallback?) { handing.withLock { self.callback = callback } }

        func startEncode(with settings: RTCVideoEncoderSettings, numberOfCores: Int32) -> Int {
            let (kbit, size) = (Int(settings.startBitrate), (Int32(settings.width), Int32(settings.height)))
            inputLock.withLock {
                generation += 1
                pending = nil
                accepting = true
                all.queue.async {
                    self.table?.leave(self)
                    self.table = nil
                    self.isOpen = true
                    (self.kbit, self.size, self.needsKey) = (kbit, size, true)
                    (self.screen, self.clock, self.asked, self.keyIsThere, self.shrink) = (nil, nil, 0, 0, 1)
                }
            }
            return 0
        }

        func release() -> Int {
            handing.withLock { callback = nil }
            inputLock.withLock {
                generation += 1
                accepting = false
                pending = nil
                all.queue.async {
                    self.isOpen = false
                    self.table?.leave(self)
                    self.table = nil
                }
            }
            return 0
        }

        func encode(_ frame: RTCVideoFrame, codecSpecificInfo: (any RTCCodecSpecificInfo)?, frameTypes: [NSNumber]) -> Int {
            guard let picture = (frame.buffer as? RTCCVPixelBuffer)?.pixelBuffer else { return -1 }
            let (stamp, at) = (UInt32(bitPattern: frame.timeStamp), frame.timeStampNs)
            let isKey = frameTypes.contains { $0.uintValue == RTCFrameType.videoFrameKey.rawValue }
            inputLock.withLock {
                guard accepting else { return }
                let schedule = pending == nil
                let needsKey = isKey || pending?.isKey == true
                if let pending, pending.at > at {
                    self.pending?.isKey = needsKey
                } else {
                    // After skipping a different picture, capture may have recycled the previous IOSurface.
                    let changed = pending.map { $0.changed || $0.pixels !== picture } ?? false
                    pending = Input(pixels: picture, stamp: stamp, at: at, isKey: needsKey, changed: changed)
                }
                if schedule { all.queue.async { [self, generation] in consume(generation) } }
            }
            return 0
        }

        private func consume(_ generation: Int) {
            let input = inputLock.withLock { () -> Input? in
                guard generation == self.generation else { return nil }
                defer { pending = nil }
                return pending
            }
            guard let input else { return }
            clock = (input.stamp, input.at)
            asked = ProcessInfo.processInfo.systemUptime
            screen = SharedVideoEncoder.screen(of: input.pixels)
            sit()
            if input.isKey, input.at >= keyIsThere { needsKey = true }
            table?.take(input.pixels, at: input.at, isKey: needsKey, changed: input.changed)
        }

        /// What this person's line carries now.
        func setBitrate(_ bitrateKbit: UInt32, framerate: UInt32) -> Int32 {
            inputLock.withLock {
                guard accepting else { return }
                all.queue.async { [self] in
                    kbit = Int(bitrateKbit)
                    sit()
                    table?.setRate()
                }
            }
            return 0
        }

        /// On the queue.
        private func sit() {
            guard isOpen, let screen else { return }
            shrink = SharedVideoEncoder.shrink(kbit, dots: Int(size.width) * Int(size.height), was: shrink)
            var kind = Kind(screen: screen, codec: codec, width: size.width / Int32(shrink) & ~1, height: size.height / Int32(shrink) & ~1)
            let others = all.seats(like: kind).filter { $0 !== self && $0.kbit > 0 }.map(\.kbit)
            kind.slowness = SharedVideoEncoder.slowness(kbit, among: others, enough: kind.enough, was: table?.kind.slowness ?? 0)
            // The chip is there for the others first.
            kind.pace = kind.slowness == 0 ? pace : min(pace, 60)
            guard table?.kind != kind else { return }
            table?.leave(self)
            table = all.table(kind)
            needsKey = true
            table?.join(self)
        }

        /// On the queue: a picture for this person, if they have what it builds on and their line is open.
        fileprivate func take(_ made: Table.Made) {
            guard let clock, kbit > 0, made.brought - asked < 1 else { return needsKey = true }
            guard made.isKey || !needsKey else { return }
            needsKey = false
            if made.isKey { keyIsThere = made.at + 300_000_000 + Int64(made.data.count) * 8_000_000 / Int64(kbit) }
            let image = RTCEncodedImage()
            (image.buffer, image.encodedWidth, image.encodedHeight) = (made.data, made.width, made.height)
            image.timeStamp = clock.stamp &+ UInt32(truncatingIfNeeded: (made.at / 1_000_000 - clock.at / 1_000_000) * 90)
            image.captureTimeMs = made.at / 1_000_000
            (image.encodeStartMs, image.encodeFinishMs) = (made.began, made.ended)
            image.frameType = made.isKey ? .videoFrameKey : .videoFrameDelta
            (image.rotation, image.qp, image.contentType) = (._0, -1, .unspecified)
            let info: any RTCCodecSpecificInfo = if codec == .h264 { Self.h264 } else { NoCodecInfo() }
            handing.withLock { _ = callback?(image, info) }
        }

        private static let h264: RTCCodecSpecificInfoH264 = {
            let info = RTCCodecSpecificInfoH264()
            info.packetizationMode = .nonInterleaved
            return info
        }()

        func implementationName() -> String { "shared" }
        /// The size stays as it is, whatever the line carries.
        func scalingSettings() -> RTCVideoEncoderQpThresholds? { nil }
        var resolutionAlignment: Int { 2 }
        var applyAlignmentToAllSimulcastLayers: Bool { false }
        var supportsNativeHandle: Bool { true }
    }

    private final class NoCodecInfo: NSObject, RTCCodecSpecificInfo {}
}

// MARK: - One encoder of the chip

/// Everything here runs on `queue`, but what the chip is asked, which may take long, runs on `chip`: nobody else waits for it.
private final class Table: @unchecked Sendable {
    struct Made {
        var data: Data, isKey: Bool, at: Int64
        var width: Int32, height: Int32, began: Int64, ended: Int64, brought: Double
    }

    let kind: SharedVideoEncoder.Kind
    private let queue: DispatchQueue
    private let isEmpty: () -> Void
    private(set) var seats: [SharedVideoEncoder.Seat] = []
    private let chip = DispatchQueue(label: "ai.xdive.shared-video-encoder.chip", qos: .userInteractive)
    /// Only on `chip`.
    private var session: VTCompressionSession?
    /// The newest picture that was made, on the clock of the pictures. And the last key picture, which needs nothing before it.
    private var newest: Int64 = 0, lastKey: Int64?
    /// The newest one that was brought: when, where it lies in memory, and whether it was made. Brought once more, it is the same one,
    /// for the screen stands still. Two different ones after each other never lie in the same place: the last one is still kept then.
    private var brought: (at: Int64, place: IOSurfaceID?, isMade: Bool, uptime: Double) = (0, nil, false, 0)
    private var wantsKey = true, inWork = 0
    private var rate = 0
    /// The chip makes a picture as large as the line carries until the next one comes. So this is the time it is told, which goes on
    /// only by how soon each picture comes after the one before it, whether that one was made or left out. By the real time, each one
    /// left out would make the next one larger, and even more would be left out.
    private var told: Int64 = 0, came: Int64 = 0, gap: Int64 = 0
    /// What was made and is still in the line, in kbit, and when that was so.
    private var owed = 0.0, owedAt: Int64 = 0, owedUptime = 0.0
    /// How large the last ones were, but for key pictures.
    private var usual = 0.0
    /// While the screen stands still the chip is told that the line carries this much, in kbit. It makes the picture sharper then,
    /// until nobody sees a difference. When that takes little, it is told more.
    private var resting: Int?
    private var last = 0.0

    /// When the chip is full only the newest unencoded picture waits, shared by all seats.
    private var waiting: CVPixelBuffer?
    private var retryAt: Int64 = 0
    private static let mostInWork = 2
    /// The line is never more than so many seconds behind. When the pictures are larger than it carries, there are fewer of them.
    private static let mostOwed = 0.05
    private static let mostResting = 200_000
    /// At least so long between two. A little less than their pace says, so a picture that comes a moment early isn't left out.
    private var pause: Int64 { kind.pace >= 120 ? 0 : 1_000_000_000 * 6 / 7 / Int64(kind.pace) }
    /// What comes after a pause is not larger than this allows, in nanoseconds. It is there soon, and sharp a moment later.
    private static let longestGap: Int64 = 1_000_000_000 / 24
    /// How often somebody who lost a picture may make everybody get a key one, in nanoseconds.
    private static let keyEvery: Int64 = 500_000_000

    init(_ kind: SharedVideoEncoder.Kind, _ queue: DispatchQueue, isEmpty: @escaping () -> Void) { (self.kind, self.queue, self.isEmpty) = (kind, queue, isEmpty) }

    func join(_ seat: SharedVideoEncoder.Seat) {
        seats.append(seat)
        setRate()
    }

    func leave(_ seat: SharedVideoEncoder.Seat) {
        seats.removeAll { $0 === seat }
        guard seats.isEmpty else { return setRate() }
        waiting = nil
        retryAt = 0
        chip.async { [self] in
            if let session { VTCompressionSessionInvalidate(session) }
            session = nil
        }
        isEmpty()
    }

    /// The first who brings a picture has it encoded.
    func take(_ picture: CVPixelBuffer, at: Int64, isKey: Bool, changed: Bool = false) {
        if isKey, lastKey.map({ at - $0 >= Self.keyEvery }) ?? true { wantsKey = true }
        if at > brought.at {
            waiting = nil
            retryAt = 0
            let place = CVPixelBufferGetIOSurface(picture).map { IOSurfaceGetID($0.takeUnretainedValue()) }
            brought = (at, place, !changed && brought.isMade && place != nil && place == brought.place, ProcessInfo.processInfo.systemUptime)
        }
        guard at > newest, at == brought.at, at - newest >= pause || wantsKey else { return }
        if at > came { (gap, came) = (min(at - came, Self.longestGap), at) }
        guard inWork < Self.mostInWork else { return waiting = picture }
        if !wantsKey, stillOwed(at) + Double(inWork) * usual > Double(rate) * Self.mostOwed {
            waiting = picture
            if inWork == 0 { scheduleRetry(at) }
            return
        }
        // Who comes in now sees something at once. It gets sharp after that.
        rest(brought.isMade && !wantsKey)
        // One a second is enough then. Without any, the others' programs ask for a key picture.
        if isSharp, at - newest < 1_000_000_000 { waiting = nil; return }
        waiting = nil
        retryAt = 0
        (newest, told, brought.isMade) = (at, told + max(gap, 1_000_000), true)
        let isKey = wantsKey, began = Self.now(), broughtUptime = brought.uptime, rate = resting ?? rate, told = told
        if isKey { (wantsKey, lastKey) = (false, at) }
        inWork += 1
        nonisolated(unsafe) let picture = picture
        chip.async { [self] in
            guard let session = session ?? make(rate) else { return queue.async { self.done(nil, at, began, broughtUptime) } }
            let error = VTCompressionSessionEncodeFrame(
                session, imageBuffer: picture, presentationTimeStamp: CMTime(value: told, timescale: 1_000_000_000), duration: .invalid,
                frameProperties: isKey ? [kVTEncodeFrameOptionKey_ForceKeyFrame: true] as CFDictionary : nil, infoFlagsOut: nil
            ) { [weak self] error, _, sample in
                guard let self else { return }
                let made = error == noErr ? sample.flatMap { Self.packed($0, self.kind.codec) } : nil
                queue.async { self.done(made, at, began, broughtUptime) }
            }
            if error != noErr { queue.async { self.done(nil, at, began, broughtUptime) } }
        }
    }

    private func done(_ made: (data: Data, isKey: Bool)?, _ at: Int64, _ began: Int64, _ broughtUptime: Double) {
        inWork -= 1
        // Give any newer input already queued during a slow callback first choice of the slot.
        defer {
            if waiting != nil {
                queue.async { [self] in
                    if let waiting { take(waiting, at: brought.at, isKey: activeSeatNeedsKey) }
                }
            }
        }
        // It made nothing of that one, so what comes next has nothing to build on.
        guard let made else { return wantsKey = true }
        let size = Double(made.data.count) * 8 / 1000
        let now = ProcessInfo.processInfo.systemUptime
        (owed, owedAt, owedUptime) = (stillOwed(at, now: now) + size, at, now)
        last = size
        if !made.isKey, resting == nil { usual += (size - usual) / 8 }
        let all = Made(data: made.data, isKey: made.isKey, at: at, width: kind.width, height: kind.height, began: began, ended: Self.now(), brought: broughtUptime)
        for seat in seats { seat.take(all) }
    }

    private var activeSeatNeedsKey: Bool { seats.contains { $0.needsKey && brought.uptime - $0.asked < 1 } }

    private func scheduleRetry(_ at: Int64) {
        guard retryAt != at else { return }
        let now = ProcessInfo.processInfo.systemUptime
        let total = (owed - Double(rate) * Self.mostOwed) / Double(max(rate, 1))
        let delay = max(0.001, total - max(0, now - owedUptime) + 0.001)
        retryAt = at
        queue.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, self.retryAt == at else { return }
            self.retryAt = 0
            if let waiting = self.waiting, self.brought.at == at {
                self.take(waiting, at: at, isKey: self.activeSeatNeedsKey)
            }
        }
    }

    private func stillOwed(_ at: Int64, now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Double {
        let elapsed = max(owedAt < at ? Double(at - owedAt) / 1e9 : 0, max(0, now - owedUptime))
        return max(0, owed - elapsed * Double(rate))
    }

    /// As much as the slowest line at this table carries.
    func setRate() {
        let least = max(100, seats.map(\.kbit).filter { $0 > 0 }.min() ?? 0)
        guard abs(least - rate) * 20 > rate else { return }
        rate = least
        if resting == nil { tell(least) }
    }

    private func rest(_ isAgain: Bool) {
        guard isAgain else {
            if resting != nil { resting = nil; tell(rate) }
            return
        }
        let next = resting.map { last < Double(rate) * 0.02 ? $0 * 5 / 4 : $0 } ?? rate * 3
        guard min(next, Self.mostResting) != resting else { return }
        resting = min(next, Self.mostResting)
        tell(resting!)
    }

    /// Nothing is left to be gained from the same picture once more.
    private var isSharp: Bool { resting == Self.mostResting && !wantsKey && last < 30 }

    private func tell(_ kbit: Int) { chip.async { [self] in if let session { Self.apply(kbit, session) } } }

    private static func apply(_ rate: Int, _ session: VTCompressionSession) {
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AverageBitRate, value: rate * 1000 as CFNumber)
        // Never more than twice as much in a quarter of a second: a picture with everything new in it would stand in the line.
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_DataRateLimits, value: [rate * 1000 / 8 / 2, 0.25] as CFArray)
    }

    /// On `chip`.
    private func make(_ rate: Int) -> VTCompressionSession? {
        guard VTCompressionSessionCreate(allocator: nil, width: kind.width, height: kind.height, codecType: kind.codec.type, encoderSpecification: nil, imageBufferAttributes: nil,
                                         compressedDataAllocator: nil, outputCallback: nil, refcon: nil, compressionSessionOut: &session) == noErr, let session else { return nil }
        let how: [CFString: Any] = [
            kVTCompressionPropertyKey_RealTime: true,
            kVTCompressionPropertyKey_AllowFrameReordering: false,
            kVTCompressionPropertyKey_PrioritizeEncodingSpeedOverQuality: true,
            kVTCompressionPropertyKey_ProfileLevel: kind.codec == .hevc ? kVTProfileLevel_HEVC_Main_AutoLevel : kVTProfileLevel_H264_ConstrainedHigh_AutoLevel,
            kVTCompressionPropertyKey_ExpectedFrameRate: kind.pace,
            kVTCompressionPropertyKey_MaxKeyFrameInterval: 1_000_000,  // only when somebody needs one
            kVTCompressionPropertyKey_ColorPrimaries: kCMFormatDescriptionColorPrimaries_ITU_R_709_2,
            kVTCompressionPropertyKey_TransferFunction: kCMFormatDescriptionTransferFunction_sRGB,
            kVTCompressionPropertyKey_YCbCrMatrix: kCMFormatDescriptionYCbCrMatrix_ITU_R_601_4,
        ]
        for (key, value) in how { VTSessionSetProperty(session, key: key, value: value as CFTypeRef) }
        Self.apply(rate, session)  // before the next line, else the first picture is made without it, and is three times as large
        VTCompressionSessionPrepareToEncodeFrames(session)
        return session
    }

    /// A note every decoder skips, about as long as a packet. WebRTC's own reader of H.265 loses its place, and shows nothing for three
    /// seconds, when the packet that starts a key picture comes to it several times. And to test a line, WebRTC sends the largest of
    /// the last packets again and again. With this behind the start, that is never the largest, however small the picture is.
    private static let spacer = Data([0, 0, 0, 1, 39 << 1, 1, 5, 255, 255, 255, 255, 110] + [UInt8](repeating: 0x55, count: 1130) + [0x80])

    private static func now() -> Int64 { Int64(DispatchTime.now().uptimeNanoseconds / 1_000_000) }

    /// As it goes over the line: each part behind a mark of its own, and before a key picture what a decoder has to know first.
    private static func packed(_ sample: CMSampleBuffer, _ codec: SharedVideoEncoder.Codec) -> (Data, isKey: Bool)? {
        guard let block = CMSampleBufferGetDataBuffer(sample), let format = CMSampleBufferGetFormatDescription(sample) else { return nil }
        let info = (CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[CFString: Any]])?.first
        let isKey = info?[kCMSampleAttachmentKey_NotSync] as? Bool != true, mark: [UInt8] = [0, 0, 0, 1]
        var out = Data(capacity: CMBlockBufferGetDataLength(block) + 256)
        if isKey {
            for i in 0..<(codec == .hevc ? 3 : 2) {
                var part: UnsafePointer<UInt8>?, size = 0
                let error = codec == .hevc
                    ? CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(format, parameterSetIndex: i, parameterSetPointerOut: &part, parameterSetSizeOut: &size, parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil)
                    : CMVideoFormatDescriptionGetH264ParameterSetAtIndex(format, parameterSetIndex: i, parameterSetPointerOut: &part, parameterSetSizeOut: &size, parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil)
                guard error == noErr, let part else { return nil }
                out.append(contentsOf: mark)
                out.append(part, count: size)
            }
            if codec == .hevc { out.append(spacer) }
        }
        let head = out.count, length = CMBlockBufferGetDataLength(block)
        out.count += length
        let copied = out.withUnsafeMutableBytes { CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: length, destination: $0.baseAddress! + head) }
        guard copied == noErr else { return nil }
        // The chip writes how long each part is. The line has the mark there, which is as long.
        var at = head
        while at + 4 <= out.count {
            let size = out[at..<at + 4].reduce(0) { $0 << 8 | Int($1) }
            out.replaceSubrange(at..<at + 4, with: mark)
            at += 4 + size
        }
        return at == out.count ? (out, isKey) : nil
    }
}
