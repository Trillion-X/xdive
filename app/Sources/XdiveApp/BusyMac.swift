import AppKit
import Carbon
import CoreAudio
import XdiveCore

/// What this Mac is busy with, in the words the shelf of moments knows (`state.busy`). It is told by macOS when something
/// changes and never looks by itself.
@MainActor final class BusyMac {
    /// What counts as what: `Resources/moments-on-a-mac.json`.
    struct Rows: Decodable {
        /// A program whose bundle id starts like this and takes sound in is on a call.
        var calls: [String] = []
        /// A program in front that asks for a password.
        var passwords: [String] = []
        /// Files that say a show or a recording is on.
        var shows: [Show] = []
        /// What a person says to end everything.
        var stop: [String] = []
    }

    /// `list` holds its stretches. One without an end (`open`) is going on: a show when `by` is `show`, else a recording.
    struct Show: Decodable {
        var file: String
        var list: String
        var open: String
        var by: String
        var show: String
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
    private var watchedPrograms: Set<AudioObjectID> = []
    private var folders: [DispatchSourceFileSystemObject] = []
    private var going: [URL: Set<String>] = [:]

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
        watchPrograms()
        rows.shows.forEach(watch)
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

    private func watchPrograms() {
        listen(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyProcessObjectList) { $0.programsChanged() }
        programsChanged()
    }

    private func programsChanged() {
        let programs = Set(Self.read(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyProcessObjectList))
        for program in programs.subtracting(watchedPrograms) {
            listen(program, kAudioProcessPropertyIsRunningInput) { $0.lookForACall() }
        }
        watchedPrograms = programs
        lookForACall()
    }

    private func lookForACall() {
        set("call", watchedPrograms.contains { program in
            guard Self.read(program, kAudioProcessPropertyIsRunningInput).first ?? 0 != 0 else { return false }
            let id = Self.bundle(of: program)
            return rows.calls.contains { id.hasPrefix($0) }
        })
    }

    private func listen(_ object: AudioObjectID, _ property: AudioObjectPropertySelector, _ then: @escaping @MainActor (BusyMac) -> Void) {
        var address = Self.address(property)
        AudioObjectAddPropertyListenerBlock(object, &address, .main) { [weak self] _, _ in
            MainActor.assumeIsolated { if let self { then(self) } }
        }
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

    // MARK: - A show, or a recording somebody asked for

    /// Looks when something in the file's folder changes. No folder: this Mac has no such program, and nothing is guessed.
    func watch(_ show: Show) {
        let file = URL(fileURLWithPath: (show.file as NSString).expandingTildeInPath)
        let folder = Darwin.open(file.deletingLastPathComponent().path, O_EVTONLY)
        guard folder >= 0 else { return }
        let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: folder, eventMask: .write, queue: .main)
        source.setEventHandler { [weak self] in MainActor.assumeIsolated { self?.look(at: file, show) } }
        source.setCancelHandler { Darwin.close(folder) }
        source.resume()
        folders.append(source)
        look(at: file, show)
    }

    private func look(at file: URL, _ show: Show) {
        let all = (try? JSONSerialization.jsonObject(with: Data(contentsOf: file))) as? [String: Any]
        let open = (all?[show.list] as? [[String: Any]] ?? []).filter { $0[show.open] is NSNull }
        going[file] = Set(open.map { $0[show.by] as? String == show.show ? "show" : "recording" })
        for word in ["show", "recording"] { set(word, going.values.contains { $0.contains(word) }) }
    }
}
