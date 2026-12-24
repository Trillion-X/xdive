// ScreenLookMacChrome/SoundRoute.swift
//
// Two pure pieces the player is built on: which output a sound goes to (or that it is held back because the chosen
// output is gone), and the voice pool that keeps at most a set number of sounds at once. No hardware in here.

import Foundation

public enum SoundRoute: Equatable, Sendable {
    /// True for an output that is headphones: Bluetooth or a wired headset (the transport names from `AudioOutputDeviceInfo`).
    public static func isHeadphones(transport: String) -> Bool {
        transport == "bluetooth" || transport == "wired_headphones"
    }

    /// The chosen output is there: play on it.
    case selected
    /// The chosen output is gone and the policy moves sound to the system output.
    case systemDefault(warning: String?)
    /// The chosen output is gone and the policy holds sound: fail closed.
    case heldBack(warning: String)

    /// The output decision. `failClosed` is true for "fail_closed_hud_only".
    public static func choose(
        selectedUID: String,
        selectedIsLive: Bool,
        defaultIsLive: Bool,
        failClosed: Bool
    ) -> SoundRoute {
        if selectedUID.isEmpty {
            return defaultIsLive
                ? .systemDefault(warning: nil)
                : .heldBack(warning: "No audio output device available · Chimes paused (HUD active)")
        }
        if selectedIsLive {
            return .selected
        }
        if failClosed {
            return .heldBack(warning: "Selected headphones disconnected · Chimes paused (HUD active)")
        }
        if defaultIsLive {
            return .systemDefault(warning: "Selected audio device disconnected · Using System Default")
        }
        return .heldBack(warning: "No audio output device available · Chimes paused (HUD active)")
    }
}

/// Keeps a fixed number of voices. A new sound takes a free voice; when none is free it takes the oldest, and the
/// sounds that are playing share the output as 1/sqrt(count) of their level.
public struct SoundVoicePool: Sendable {
    public struct Slot: Equatable, Sendable {
        public var active = false
        public var baseGain: Float = 0
        public var token: UInt64 = 0
        public var startedAt: UInt64 = 0
    }

    public struct Claim: Equatable, Sendable {
        public let slot: Int
        public let token: UInt64
        /// True when a sound that was playing was cut to make room.
        public let stolen: Bool
    }

    public private(set) var slots: [Slot]
    private var nextToken: UInt64 = 1

    public init(capacity: Int) {
        slots = Array(repeating: Slot(), count: max(1, capacity))
    }

    public var activeCount: Int { slots.filter(\.active).count }

    public mutating func claim(gain: Float, now: UInt64) -> Claim {
        let slot: Int
        let stolen: Bool
        if let free = slots.firstIndex(where: { !$0.active }) {
            slot = free
            stolen = false
        } else {
            slot = slots.enumerated().min(by: { $0.element.startedAt < $1.element.startedAt })?.offset ?? 0
            stolen = true
        }
        nextToken &+= 1
        slots[slot] = Slot(active: true, baseGain: gain, token: nextToken, startedAt: now)
        return Claim(slot: slot, token: nextToken, stolen: stolen)
    }

    /// Frees a slot when its sound has played. False if the slot was reused since, so the old sound does not free it.
    @discardableResult
    public mutating func finish(slot: Int, token: UInt64) -> Bool {
        guard slots.indices.contains(slot), slots[slot].token == token else { return false }
        slots[slot].active = false
        slots[slot].baseGain = 0
        return true
    }

    /// Frees every slot and invalidates the sounds that were on them.
    public mutating func stopAll() {
        for i in slots.indices {
            slots[i].token &+= 1
            slots[i].active = false
            slots[i].baseGain = 0
        }
    }

    /// The level each active slot plays at now.
    public func volumes() -> [(slot: Int, volume: Float)] {
        let activeCount = max(1, self.activeCount)
        let polyScale = 1.0 / sqrt(Float(activeCount))
        return slots.enumerated().compactMap { index, slot in
            slot.active ? (index, min(1.0, slot.baseGain * polyScale)) : nil
        }
    }
}
