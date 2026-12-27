import AppKit
import Carbon
import CoreAudio
import XdiveCore

/// What this Mac is busy with, in the words the shelf of moments knows (`state.busy`). Audio activity is sampled only during playback.
@MainActor final class BusyMac {
    /// What counts as what: `Resources/moments-on-a-mac.json`.
    struct Rows: Decodable {
        /// A program whose bundle id starts like this and takes sound in is on a call.
        var calls: [String] = []
        /// A program in front that asks for a password.
        var passwords: [String] = []
        /// What a person says to end everything.
        var stop: [String] = []
    }

    let rows: Rows
    private(set) var words: Set<String> = []
    private(set) var calm = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
    /// Called after `words` or `calm` changed.
    var changed: () -> Void = {}
    var locked: (Bool) -> Void = { _ in }
    /// Asked once, when a moment nobody tapped wants to start. Nil: it may. Otherwise how many seconds it waits before it
    /// plays all the same, and after how many it is dropped.
    var hands: () -> (wait: Double, drop: Double)? = { nil }

    private var started = false
    private var asleep: Set<String> = []  // The screen, the lock and the session each have their own say.
    typealias Activity = (inputs: [(pid: Int32, bundle: String)], capturesAudio: Bool)
    var activity: (() -> Activity)?

    init(rows: Rows = Rows()) { self.rows = rows }

    static func shippedRows() -> Rows {
        let file = XdiveDataRegistry.find("moments-on-a-mac.json") ?? XdiveDataRegistry.find("app/Resources/moments-on-a-mac.json")
        return file.flatMap { try? JSONDecoder().decode(Rows.self, from: Data(contentsOf: $0)) } ?? Rows()
    }

    func set(_ word: String, _ on: Bool) {
        guard words.contains(word) != on else { return }
        if on { words.insert(word) } else { words.remove(word) }
        changed()
    }

    /// Listens to this Mac, from the first time on.
    func start() {
        guard !started else { return }
        started = true
        hands = { [rows] in Self.handsNow(rows) }
        let workspace = NSWorkspace.shared.notificationCenter
        hear(workspace, NSWorkspace.screensDidSleepNotification) { $0.sleeps("screen", true) }
        hear(workspace, NSWorkspace.screensDidWakeNotification) { $0.sleeps("screen", false) }
        hear(workspace, NSWorkspace.sessionDidResignActiveNotification) { $0.sleeps("session", true) }
        hear(workspace, NSWorkspace.sessionDidBecomeActiveNotification) { $0.sleeps("session", false) }
        hear(DistributedNotificationCenter.default(), .init("com.apple.screenIsLocked")) { $0.sleeps("lock", true) }
        hear(DistributedNotificationCenter.default(), .init("com.apple.screenIsUnlocked")) { $0.sleeps("lock", false) }
        hear(workspace, NSWorkspace.accessibilityDisplayOptionsDidChangeNotification) {
            $0.calm = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
            $0.changed()
        }
        activity = Self.currentActivity
    }

    private func hear(_ center: NotificationCenter, _ name: Notification.Name, _ then: @escaping @MainActor (BusyMac) -> Void) {
        center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { if let self { then(self) } }
        }
    }

    func sleeps(_ what: String, _ on: Bool) {
        let away = asleep.contains("lock") || asleep.contains("session")
        if on { asleep.insert(what) } else { asleep.remove(what) }
        set("asleep", !asleep.isEmpty)
        let isAway = asleep.contains("lock") || asleep.contains("session")
        if isAway != away { locked(isAway) }
    }

    private static func handsNow(_ rows: Rows) -> (wait: Double, drop: Double)? {
        let front = NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? ""
        if IsSecureEventInputEnabled() || rows.passwords.contains(front) { return (.infinity, 120) }
        let sinceKey = CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: .keyDown)
        return sinceKey < 2 ? (10, .infinity) : nil
    }

    // MARK: - A call: another program takes sound in

    func sample() {
        guard let activity else { return }
        let (inputs, capturesAudio) = activity()
        let others = inputs.filter { $0.pid != ProcessInfo.processInfo.processIdentifier }
        let call = { (id: String) in self.rows.calls.contains { id.hasPrefix($0) } }
        set("call", others.contains { call($0.bundle) })
        set("recording", capturesAudio || others.contains { !call($0.bundle) })
    }

    private static func currentActivity() -> Activity {
        let processes = read(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyProcessObjectList)
        let inputs = processes.compactMap { program -> (Int32, String)? in
            guard read(program, kAudioProcessPropertyIsRunningInput).first == 1,
                  let pid = read(program, kAudioProcessPropertyPID).first else { return nil }
            return (Int32(bitPattern: pid), bundle(of: program))
        }
        // xDive uses ScreenCaptureKit without audio and creates no system audio taps.
        // Core Audio exposes public taps. A video-only stream has no equivalent public list.
        let capturesAudio: Bool
        if #available(macOS 14.2, *) {
            capturesAudio = !read(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyTapList).isEmpty
        } else {
            capturesAudio = false
        }
        return (inputs, capturesAudio)
    }

    func stopSampling() {
        guard activity != nil else { return }
        set("call", false)
        set("recording", false)
    }

    private static func address(_ property: AudioObjectPropertySelector) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: property, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    }

    /// A property that is one number or a list of them. Empty when there is none.
    private static func read(_ object: AudioObjectID, _ property: AudioObjectPropertySelector) -> [UInt32] {
        var address = Self.address(property)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(object, &address, 0, nil, &size) == noErr, size >= 4 else { return [] }
        var numbers = [UInt32](repeating: 0, count: Int(size) / 4)
        guard AudioObjectGetPropertyData(object, &address, 0, nil, &size, &numbers) == noErr else { return [] }
        return Array(numbers.prefix(Int(size) / 4))
    }

    private static func bundle(of program: AudioObjectID) -> String {
        var address = Self.address(kAudioProcessPropertyBundleID)
        var name: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(program, &address, 0, nil, &size, &name) == noErr else { return "" }
        return name?.takeRetainedValue() as String? ?? ""
    }
}
