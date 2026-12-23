import Foundation
#if os(watchOS)
import WatchKit
#elseif canImport(UIKit)
import UIKit
#endif

/// Semantic haptic catalog for all 9 Watch/mobile continuity moments with
/// strict 1500 ms monotonic per-moment debounce matching `device-mirrors-and-sync.json`.
public final class WatchFeelCatalog: @unchecked Sendable {
    public static let defaultRepeatGapMs: Int64 = 1500
    public static let shared = WatchFeelCatalog()

    public let moments: [WatchFeelMoment]
    private var lastPlayedMs: [String: Int64] = [:]
    private let lock = NSLock()
    private let onPlayHook: (@Sendable (WatchFeelMoment) -> Void)?

    public static let builtInMoments: [WatchFeelMoment] = [
        WatchFeelMoment(
            id: "ai-needs-you-notice",
            feel: "notice-arrived",
            eventKind: "ai_needs_you",
            matchKey: "urgency",
            matchValue: "normal",
            repeatGapMs: defaultRepeatGapMs,
            events: [WatchHapticEvent(type: "notification", at: 0.0, intensity: 0.75, sharpness: 0.60, duration: 0.12)]
        ),
        WatchFeelMoment(
            id: "ai-needs-approval",
            feel: "approval-needed",
            eventKind: "ai_needs_you",
            matchKey: "urgency",
            matchValue: "approval",
            repeatGapMs: defaultRepeatGapMs,
            events: [
                WatchHapticEvent(type: "directionUp", at: 0.0, intensity: 0.85, sharpness: 0.70, duration: 0.10),
                WatchHapticEvent(type: "click", at: 0.14, intensity: 0.60, sharpness: 0.80, duration: 0.08),
            ]
        ),
        WatchFeelMoment(
            id: "ai-urgent-handoff",
            feel: "urgent-handoff",
            eventKind: "ai_needs_you",
            matchKey: "urgency",
            matchValue: "urgent",
            repeatGapMs: defaultRepeatGapMs,
            events: [
                WatchHapticEvent(type: "retry", at: 0.0, intensity: 1.0, sharpness: 0.90, duration: 0.14),
                WatchHapticEvent(type: "notification", at: 0.18, intensity: 0.90, sharpness: 0.80, duration: 0.14),
            ]
        ),
        WatchFeelMoment(
            id: "xdive-confirm-pill-ok",
            feel: "confirm-done",
            eventKind: "xdive_confirm_pill",
            matchKey: "state",
            matchValue: "confirmed",
            repeatGapMs: defaultRepeatGapMs,
            events: [
                WatchHapticEvent(type: "click", at: 0.0, intensity: 0.45, sharpness: 0.80),
                WatchHapticEvent(type: "success", at: 0.09, intensity: 0.80, sharpness: 0.70),
            ]
        ),
        WatchFeelMoment(
            id: "xdive-peer-arrived",
            feel: "peer-arrived",
            eventKind: "xdive_room_peer",
            matchKey: "state",
            matchValue: "joined",
            repeatGapMs: defaultRepeatGapMs,
            events: [WatchHapticEvent(type: "click", at: 0.0, intensity: 0.35, sharpness: 0.75)]
        ),
        WatchFeelMoment(
            id: "xdive-silent-cue-ack",
            feel: "silent-cue-ack",
            eventKind: "xdive_silent_speech",
            matchKey: "state",
            matchValue: "matched",
            repeatGapMs: defaultRepeatGapMs,
            events: [
                WatchHapticEvent(type: "click", at: 0.0, intensity: 0.40, sharpness: 0.85),
                WatchHapticEvent(type: "click", at: 0.10, intensity: 0.40, sharpness: 0.85),
            ]
        ),
        WatchFeelMoment(
            id: "xdive-voice-queued",
            feel: "voice-queued",
            eventKind: "xdive_voice_steer",
            matchKey: "state",
            matchValue: "queued_offline",
            repeatGapMs: defaultRepeatGapMs,
            events: [WatchHapticEvent(type: "notification", at: 0.0, intensity: 0.50, sharpness: 0.40)]
        ),
        WatchFeelMoment(
            id: "xdive-barge-in-paused",
            feel: "paused-ack",
            eventKind: "xdive_attention",
            matchKey: "state",
            matchValue: "paused",
            repeatGapMs: defaultRepeatGapMs,
            events: [WatchHapticEvent(type: "directionUp", at: 0.0, intensity: 0.60, sharpness: 0.50, duration: 0.09)]
        ),
        WatchFeelMoment(
            id: "xdive-room-error",
            feel: "press-failed",
            eventKind: "xdive_room_error",
            matchKey: "urgency",
            matchValue: "error",
            repeatGapMs: defaultRepeatGapMs,
            events: [
                WatchHapticEvent(type: "notification", at: 0.0, intensity: 0.95, sharpness: 0.90, duration: 0.14),
                WatchHapticEvent(type: "notification", at: 0.20, intensity: 0.95, sharpness: 0.90, duration: 0.14),
            ]
        ),
    ]

    public init(
        moments: [WatchFeelMoment] = WatchFeelCatalog.builtInMoments,
        onPlayHook: (@Sendable (WatchFeelMoment) -> Void)? = nil
    ) {
        self.moments = moments
        self.onPlayHook = onPlayHook
    }

    public func moment(id: String) -> WatchFeelMoment? {
        moments.first { $0.id == id }
    }

    public func match(eventKind: String, payload: [String: String]) -> WatchFeelMoment? {
        moments.first { moment in
            moment.eventKind == eventKind && payload[moment.matchKey] == moment.matchValue
        }
    }

    /// Evaluates whether a moment is allowed to fire under the 1500 ms monotonic debounce gate.
    @discardableResult
    public func trigger(id: String, nowMs: Int64? = nil) -> Bool {
        guard let moment = moment(id: id) else { return false }
        let stamp = nowMs ?? Self.monotonicMs()
        lock.lock()
        if let prev = lastPlayedMs[moment.id], stamp >= prev, (stamp - prev) < moment.repeatGapMs {
            lock.unlock()
            return false
        }
        lastPlayedMs[moment.id] = stamp
        lock.unlock()

        if let onPlayHook {
            onPlayHook(moment)
        } else {
            playNative(moment)
        }
        return true
    }

    public func resetDebounce() {
        lock.lock()
        lastPlayedMs.removeAll()
        lock.unlock()
    }

    private func playNative(_ moment: WatchFeelMoment) {
        #if os(watchOS)
        let device = WKInterfaceDevice.current()
        for event in moment.events {
            let hapticType = Self.wkHapticType(for: event)
            if event.at <= 0.001 {
                device.play(hapticType)
            } else {
                DispatchQueue.main.asyncAfter(deadline: .now() + event.at) {
                    device.play(hapticType)
                }
            }
        }
        #elseif canImport(UIKit)
        DispatchQueue.main.async {
            let generator = UINotificationFeedbackGenerator()
            generator.prepare()
            if moment.id == "xdive-room-error" {
                generator.notificationOccurred(.error)
            } else if moment.id == "xdive-confirm-pill-ok" {
                generator.notificationOccurred(.success)
            } else if moment.id == "ai-needs-approval" || moment.id == "ai-urgent-handoff" {
                generator.notificationOccurred(.warning)
            } else {
                let impact = UIImpactFeedbackGenerator(style: .light)
                impact.impactOccurred(intensity: CGFloat(moment.events.first?.intensity ?? 0.5))
            }
        }
        #endif
    }

    #if os(watchOS)
    private static func wkHapticType(for event: WatchHapticEvent) -> WKHapticType {
        switch event.type {
        case "success": return .success
        case "retry": return .retry
        case "directionUp": return .directionUp
        case "click": return .click
        default:
            if (event.duration ?? 0) > 0 { return .directionUp }
            if event.sharpness >= 0.6 && event.intensity < 0.5 { return .click }
            if event.intensity >= 0.7 { return .success }
            return .notification
        }
    }
    #endif

    public static func monotonicMs() -> Int64 {
        Int64(ProcessInfo.processInfo.systemUptime * 1000.0)
    }
}
