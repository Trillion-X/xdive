import Foundation

/// Who acts in an app now. An app sends all its keys to one of its windows, so whoever acts in it from afar has the app to
/// themselves until they are done. Without this, words meant for one window landed in another (three AIs in one app, Dec 24 2026).
public final class AppKeys: @unchecked Sendable {
    public static let shared = AppKeys()

    private let lock = NSLock()
    private var users: [pid_t: (who: ObjectIdentifier, times: Int, isPerson: Bool)] = [:]

    public init() {}

    /// Whoever has it may take it again: a step can hold another one.
    func tryTake(_ pid: pid_t, for who: AnyObject, isPerson: Bool = false) -> Bool {
        lock.withLock {
            let user = users[pid] ?? (ObjectIdentifier(who), 0, isPerson)
            guard user.who == ObjectIdentifier(who) else { return false }
            users[pid] = (user.who, user.times + 1, isPerson)
            return true
        }
    }

    func leave(_ pid: pid_t, for who: AnyObject) {
        lock.withLock {
            guard let user = users[pid], user.who == ObjectIdentifier(who) else { return }
            users[pid] = user.times > 1 ? (user.who, user.times - 1, user.isPerson) : nil
        }
    }

    func isPersons(_ pid: pid_t) -> Bool { lock.withLock { users[pid]?.isPerson == true } }

    /// Waits for whoever has it, and holds the thread meanwhile.
    func take(_ pid: pid_t, for who: AnyObject, within seconds: Double) -> Bool {
        let end = Date().addingTimeInterval(seconds)
        while !tryTake(pid, for: who) {
            guard Date() < end else { return false }
            usleep(5_000)
        }
        return true
    }

    /// The same without holding a thread.
    func take(_ pid: pid_t, for who: AnyObject, isPerson: Bool = false, within seconds: Double) async -> Bool {
        let end = Date().addingTimeInterval(seconds)
        while !tryTake(pid, for: who, isPerson: isPerson) {
            guard Date() < end else { return false }
            try? await Task.sleep(for: .milliseconds(5))
        }
        return true
    }
}
