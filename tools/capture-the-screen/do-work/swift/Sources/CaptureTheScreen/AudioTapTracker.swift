import CoreAudio
import Foundation
import os

/// Tracks Core Audio system-audio process taps created by this process's ScreenCaptureKit audio
/// streams so callers can distinguish external system-audio capture from their own streams.
///
/// Ownership follows Core Audio process physics: every tap created by this process reports
/// `ownerPID == currentPID`. Active capture sessions are tracked by distinct session tokens (plus
/// a dedicated anonymous counter for legacy callers) so ending one session never erases taps while
/// another in-process session remains active, and anonymous teardown can never remove a named session.
public final class AudioTapTracker: @unchecked Sendable {
    public static let shared = AudioTapTracker()

    /// Dedicated sentinel ID returned by the legacy no-sessionID `completeOwnCapture(before:...)` overload.
    public static let anonymousSessionID = UUID(uuidString: "00000000-0000-0000-0000-000000000000")!

    public typealias TapListReader = @Sendable () -> [AudioObjectID]
    public typealias TapOwnerPIDReader = @Sendable (AudioObjectID) -> pid_t?

    private struct State {
        /// Active named capture sessions (each `MacCaptureSession` run gets its own UUID).
        var namedSessionIDs: Set<UUID> = []
        /// Reference count of active legacy anonymous sessions.
        var anonymousSessionCount: Int = 0
        /// Union of verified in-process taps (`ownerPID == currentPID`) active across all sessions.
        var verifiedOwnTapIDs: Set<AudioObjectID> = []
    }

    public let currentPID: pid_t
    private let lock = OSAllocatedUnfairLock(initialState: State())

    public init(currentPID: pid_t = getpid()) {
        self.currentPID = currentPID
    }

    /// Reads the current macOS 14.2+ `kAudioHardwarePropertyTapList` (returns empty on macOS 13.x).
    public static func systemTapIDs() -> [AudioObjectID] {
        if #available(macOS 14.2, *) {
            var address = AudioObjectPropertyAddress(
                mSelector: kAudioHardwarePropertyTapList,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            let systemObject = AudioObjectID(kAudioObjectSystemObject)
            var dataSize: UInt32 = 0
            guard AudioObjectGetPropertyDataSize(systemObject, &address, 0, nil, &dataSize) == noErr,
                  dataSize >= MemoryLayout<AudioObjectID>.size else {
                return []
            }
            let count = Int(dataSize) / MemoryLayout<AudioObjectID>.size
            var tapIDs = [AudioObjectID](repeating: 0, count: count)
            guard AudioObjectGetPropertyData(systemObject, &address, 0, nil, &dataSize, &tapIDs) == noErr else {
                return []
            }
            let actualCount = Int(dataSize) / MemoryLayout<AudioObjectID>.size
            return Array(tapIDs.prefix(actualCount))
        } else {
            return []
        }
    }

    /// Reads the owning process PID for a Core Audio tap object when Core Audio exposes it.
    ///
    /// Queries `kAudioObjectPropertyOwner` -> `kAudioProcessPropertyPID` (falling back to direct
    /// `kAudioProcessPropertyPID` on the tap object). Returns `nil` when Core Audio reports no
    /// process object owner.
    public static func ownerPID(for tapID: AudioObjectID) -> pid_t? {
        if #available(macOS 14.2, *) {
            if let ownerObject = readAudioObjectID(tapID, selector: kAudioObjectPropertyOwner),
               ownerObject != AudioObjectID(kAudioObjectUnknown),
               ownerObject != AudioObjectID(kAudioObjectSystemObject),
               let pid = readPID(ownerObject) {
                return pid
            }
            if let directPID = readPID(tapID) {
                return directPID
            }
            return nil
        } else {
            return nil
        }
    }

    /// Snapshots existing system audio taps immediately before starting an in-process audio capture stream.
    public func beginOwnCapture(readTaps: TapListReader = { AudioTapTracker.systemTapIDs() }) -> Set<AudioObjectID> {
        Set(readTaps())
    }

    /// Registers verified in-process system audio taps for a specific named capture session token.
    ///
    /// Fails closed: only taps positively verified as owned by `currentPID` are recorded.
    /// Verified taps are unioned across active sessions so overlapping startups never misattribute
    /// or erase another live session's taps.
    public func completeOwnCapture(
        for sessionID: UUID,
        before: Set<AudioObjectID>,
        readTaps: TapListReader = { AudioTapTracker.systemTapIDs() },
        readOwnerPID: TapOwnerPIDReader = { AudioTapTracker.ownerPID(for: $0) }
    ) {
        lock.withLock { state in
            let current = Set(readTaps())
            let verifiedCurrent = Set(current.filter { readOwnerPID($0) == currentPID })
            if sessionID == Self.anonymousSessionID {
                state.anonymousSessionCount += 1
            } else {
                state.namedSessionIDs.insert(sessionID)
            }
            state.verifiedOwnTapIDs.formUnion(verifiedCurrent)
        }
    }

    /// Legacy convenience overload registering verified in-process taps under `anonymousSessionID`.
    @discardableResult
    public func completeOwnCapture(
        before: Set<AudioObjectID>,
        readTaps: TapListReader = { AudioTapTracker.systemTapIDs() },
        readOwnerPID: TapOwnerPIDReader = { AudioTapTracker.ownerPID(for: $0) }
    ) -> UUID {
        completeOwnCapture(
            for: Self.anonymousSessionID,
            before: before,
            readTaps: readTaps,
            readOwnerPID: readOwnerPID
        )
        return Self.anonymousSessionID
    }

    /// Ends tap tracking for a specific session token (including `anonymousSessionID`).
    ///
    /// Clears `ownTapIDs` only when NO sessions remain active. When `readTaps` is supplied while
    /// another session remains active, `readTaps()` is invoked strictly INSIDE the lock AFTER
    /// updating session membership so a stale pre-lock snapshot can never erase a newly registered tap.
    public func endOwnCapture(
        for sessionID: UUID,
        readTaps: TapListReader? = nil
    ) {
        lock.withLock { state in
            if sessionID == Self.anonymousSessionID {
                guard state.anonymousSessionCount > 0 else { return }
                state.anonymousSessionCount -= 1
            } else {
                state.namedSessionIDs.remove(sessionID)
            }

            if state.namedSessionIDs.isEmpty && state.anonymousSessionCount == 0 {
                state.verifiedOwnTapIDs.removeAll()
            } else if let readTaps {
                let liveTaps = Set(readTaps())
                state.verifiedOwnTapIDs.formIntersection(liveTaps)
            }
        }
    }

    /// Ends one legacy anonymous session. NEVER removes or disturbs named sessions, and reads
    /// live taps strictly inside the lock when pruning remaining anonymous sessions.
    public func endOwnCapture(readTaps: TapListReader = { AudioTapTracker.systemTapIDs() }) {
        lock.withLock { state in
            guard state.anonymousSessionCount > 0 else { return }
            state.anonymousSessionCount -= 1
            if state.namedSessionIDs.isEmpty && state.anonymousSessionCount == 0 {
                state.verifiedOwnTapIDs.removeAll()
            } else if state.namedSessionIDs.isEmpty {
                let liveTaps = Set(readTaps())
                state.verifiedOwnTapIDs.formIntersection(liveTaps)
            }
        }
    }

    /// Returns `true` when any active Core Audio system tap is owned by another PID OR has an
    /// unidentified (`nil`) owner PID (fail-safe: never hides an external recorder).
    public func hasExternalAudioCapture(
        readTaps: TapListReader = { AudioTapTracker.systemTapIDs() },
        readOwnerPID: TapOwnerPIDReader = { AudioTapTracker.ownerPID(for: $0) }
    ) -> Bool {
        let current = Set(readTaps())
        for tapID in current {
            guard let pid = readOwnerPID(tapID) else {
                // Fail closed: unidentified taps are treated as potentially external.
                return true
            }
            if pid != currentPID {
                return true
            }
        }
        return false
    }

    /// Snapshot of currently tracked verified in-process tap IDs while at least one session is active.
    public var ownTapIDs: Set<AudioObjectID> {
        lock.withLock { $0.verifiedOwnTapIDs }
    }

    /// Number of active in-process audio capture sessions tracked (named + anonymous).
    public var activeSessionCount: Int {
        lock.withLock { $0.namedSessionIDs.count + $0.anonymousSessionCount }
    }

    /// Clears all tracked tap state (intended for tests and clean teardown).
    public func reset() {
        lock.withLock { state in
            state.namedSessionIDs.removeAll()
            state.anonymousSessionCount = 0
            state.verifiedOwnTapIDs.removeAll()
        }
    }

    // MARK: - Core Audio Helpers

    private static func readAudioObjectID(
        _ objectID: AudioObjectID,
        selector: AudioObjectPropertySelector
    ) -> AudioObjectID? {
        var address = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var value = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(objectID, &address, 0, nil, &size, &value) == noErr else {
            return nil
        }
        return value
    }

    private static func readPID(_ objectID: AudioObjectID) -> pid_t? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioProcessPropertyPID,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var pid: pid_t = 0
        var size = UInt32(MemoryLayout<pid_t>.size)
        guard AudioObjectGetPropertyData(objectID, &address, 0, nil, &size, &pid) == noErr, pid > 0 else {
            return nil
        }
        return pid
    }
}
