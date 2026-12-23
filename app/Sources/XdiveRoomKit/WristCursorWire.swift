import Foundation

/// Compact 20-byte BLE wrist-cursor command frame using largest-dropped unit quaternion encoding.
/// Clean-room adaptation of the MIT Apple-Watch-Cursor wire format plus tap-age backdating.
///
/// Byte layout (20 bytes, little-endian):
/// - `[0]`:     version (0x01)
/// - `[1]`:     flags (bit 0: primaryClick, bit 1: secondaryClick, bit 2: recalibrate, bit 3: scrollActive, bits 4..5: droppedQuatIndex)
/// - `[2..3]`:  seq (`UInt16`)
/// - `[4..5]`:  ageMs (`UInt16`, tap-start backdating in milliseconds)
/// - `[6..7]`:  dx (`Int16`, delta pixels / normalized units)
/// - `[8..9]`:  dy (`Int16`)
/// - `[10..11]`: scrollDelta (`Int16`)
/// - `[12..13]`: q0 (`Int16`, scaled by 32767)
/// - `[14..15]`: q1 (`Int16`, scaled by 32767)
/// - `[16..17]`: q2 (`Int16`, scaled by 32767)
/// - `[18..19]`: crc16-ccitt truncated (`UInt16`)
public struct WristCursorFrame: Sendable, Equatable {
    public static let wireByteCount = 20
    public static let version: UInt8 = 0x01

    public struct Flags: OptionSet, Sendable, Equatable {
        public let rawValue: UInt8
        public init(rawValue: UInt8) { self.rawValue = rawValue }

        public static let primaryClick = Flags(rawValue: 1 << 0)
        public static let secondaryClick = Flags(rawValue: 1 << 1)
        public static let recalibrate = Flags(rawValue: 1 << 2)
        public static let scrollActive = Flags(rawValue: 1 << 3)
    }

    public struct Quaternion: Sendable, Equatable {
        public var x: Double
        public var y: Double
        public var z: Double
        public var w: Double

        public init(x: Double, y: Double, z: Double, w: Double) {
            self.x = x
            self.y = y
            self.z = z
            self.w = w
        }

        public static let identity = Quaternion(x: 0, y: 0, z: 0, w: 1)

        public var normalized: Quaternion {
            let mag = sqrt(x * x + y * y + z * z + w * w)
            guard mag > 1e-12 else { return .identity }
            return Quaternion(x: x / mag, y: y / mag, z: z / mag, w: w / mag)
        }
    }

    public var flags: Flags
    public var seq: UInt16
    public var ageMs: UInt16
    public var dx: Int16
    public var dy: Int16
    public var scrollDelta: Int16
    public var orientation: Quaternion

    public init(
        flags: Flags = [],
        seq: UInt16 = 0,
        ageMs: UInt16 = 0,
        dx: Int16 = 0,
        dy: Int16 = 0,
        scrollDelta: Int16 = 0,
        orientation: Quaternion = .identity
    ) {
        self.flags = flags
        self.seq = seq
        self.ageMs = ageMs
        self.dx = dx
        self.dy = dy
        self.scrollDelta = scrollDelta
        self.orientation = orientation.normalized
    }

    public func encode() -> Data {
        let q = orientation.normalized
        let comps = [q.x, q.y, q.z, q.w]
        var maxIdx = 0
        var maxAbs = abs(comps[0])
        for i in 1..<4 where abs(comps[i]) > maxAbs {
            maxIdx = i
            maxAbs = abs(comps[i])
        }
        // Flip sign so the dropped largest component is always non-negative.
        let sign: Double = comps[maxIdx] < 0 ? -1.0 : 1.0
        var packed: [Int16] = []
        packed.reserveCapacity(3)
        for i in 0..<4 where i != maxIdx {
            let val = max(-1.0, min(1.0, comps[i] * sign))
            packed.append(Int16((val * 32767.0).rounded()))
        }

        var bytes = [UInt8](repeating: 0, count: Self.wireByteCount)
        bytes[0] = Self.version
        bytes[1] = (flags.rawValue & 0x0F) | UInt8((maxIdx & 0x03) << 4)
        Self.writeUInt16LE(seq, into: &bytes, at: 2)
        Self.writeUInt16LE(ageMs, into: &bytes, at: 4)
        Self.writeInt16LE(dx, into: &bytes, at: 6)
        Self.writeInt16LE(dy, into: &bytes, at: 8)
        Self.writeInt16LE(scrollDelta, into: &bytes, at: 10)
        Self.writeInt16LE(packed[0], into: &bytes, at: 12)
        Self.writeInt16LE(packed[1], into: &bytes, at: 14)
        Self.writeInt16LE(packed[2], into: &bytes, at: 16)
        let crc = Self.checksum(bytes[0..<18])
        Self.writeUInt16LE(crc, into: &bytes, at: 18)
        return Data(bytes)
    }

    public static func decode(_ data: Data) -> WristCursorFrame? {
        guard data.count == wireByteCount else { return nil }
        let bytes = Array(data)
        guard bytes[0] == version else { return nil }
        let expectedCRC = checksum(bytes[0..<18])
        let actualCRC = readUInt16LE(bytes, at: 18)
        guard actualCRC == expectedCRC else { return nil }

        let rawFlags = bytes[1]
        let flags = Flags(rawValue: rawFlags & 0x0F)
        let droppedIdx = Int((rawFlags >> 4) & 0x03)
        let seq = readUInt16LE(bytes, at: 2)
        let ageMs = readUInt16LE(bytes, at: 4)
        let dx = readInt16LE(bytes, at: 6)
        let dy = readInt16LE(bytes, at: 8)
        let scrollDelta = readInt16LE(bytes, at: 10)

        let p0 = Double(readInt16LE(bytes, at: 12)) / 32767.0
        let p1 = Double(readInt16LE(bytes, at: 14)) / 32767.0
        let p2 = Double(readInt16LE(bytes, at: 16)) / 32767.0
        let sumSq = p0 * p0 + p1 * p1 + p2 * p2
        let missing = sqrt(max(0.0, 1.0 - sumSq))

        var comps = [0.0, 0.0, 0.0, 0.0]
        let kept = [p0, p1, p2]
        var cursor = 0
        for i in 0..<4 {
            if i == droppedIdx {
                comps[i] = missing
            } else {
                comps[i] = kept[cursor]
                cursor += 1
            }
        }
        return WristCursorFrame(
            flags: flags,
            seq: seq,
            ageMs: ageMs,
            dx: dx,
            dy: dy,
            scrollDelta: scrollDelta,
            orientation: Quaternion(x: comps[0], y: comps[1], z: comps[2], w: comps[3])
        )
    }

    private static func writeUInt16LE(_ value: UInt16, into bytes: inout [UInt8], at offset: Int) {
        bytes[offset] = UInt8(value & 0xFF)
        bytes[offset + 1] = UInt8((value >> 8) & 0xFF)
    }

    private static func writeInt16LE(_ value: Int16, into bytes: inout [UInt8], at offset: Int) {
        writeUInt16LE(UInt16(bitPattern: value), into: &bytes, at: offset)
    }

    private static func readUInt16LE(_ bytes: [UInt8], at offset: Int) -> UInt16 {
        UInt16(bytes[offset]) | (UInt16(bytes[offset + 1]) << 8)
    }

    private static func readInt16LE(_ bytes: [UInt8], at offset: Int) -> Int16 {
        Int16(bitPattern: readUInt16LE(bytes, at: offset))
    }

    private static func checksum(_ slice: ArraySlice<UInt8>) -> UInt16 {
        var crc: UInt16 = 0xFFFF
        for byte in slice {
            crc ^= UInt16(byte) << 8
            for _ in 0..<8 {
                if (crc & 0x8000) != 0 {
                    crc = (crc << 1) ^ 0x1021
                } else {
                    crc <<= 1
                }
            }
        }
        return crc
    }
}

/// Fail-closed host & wrist cursor gate. Always starts `false` and automatically
/// disarms on disconnect or wrist-down so a Watch never fires unintended clicks.
public final class WristCursorSessionGate: @unchecked Sendable {
    public private(set) var isEnabled: Bool = false
    public private(set) var isWristRaised: Bool = true
    public private(set) var rotationVetoRadPerS: Double
    private let lock = NSLock()

    public init(rotationVetoRadPerS: Double = 3.0) {
        self.rotationVetoRadPerS = rotationVetoRadPerS
    }

    public var canEmitPointer: Bool {
        lock.lock()
        defer { lock.unlock() }
        return isEnabled && isWristRaised
    }

    public func setEnabled(_ enabled: Bool) {
        lock.lock()
        isEnabled = enabled
        lock.unlock()
    }

    public func handleWristDown() {
        lock.lock()
        isWristRaised = false
        isEnabled = false
        lock.unlock()
    }

    public func handleWristRaised() {
        lock.lock()
        isWristRaised = true
        lock.unlock()
    }

    public func handleReconnect() {
        lock.lock()
        isEnabled = false
        lock.unlock()
    }

    public func shouldVetoTap(angularSpeedRadPerS: Double) -> Bool {
        angularSpeedRadPerS > rotationVetoRadPerS
    }
}
