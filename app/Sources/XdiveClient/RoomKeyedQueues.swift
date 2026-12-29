import Foundation

/// One ordered queue per key. Work for one key runs in the order it was submitted, and each key's queue runs
/// beside the others, so a slow key (a slow post to one person) delays nobody else.
@MainActor
final class RoomKeyedQueues<Item: Sendable> {
    private var pending: [String: [Item]] = [:]
    private var consumers: [String: Task<Void, Never>] = [:]
    private let work: @MainActor @Sendable (Item) async -> Void

    var activeCount: Int { consumers.count }

    init(work: @escaping @MainActor @Sendable (Item) async -> Void) {
        self.work = work
    }

    /// Queues an item for a key, starting that key's worker if none is running.
    func submit(_ item: Item, key: String) {
        pending[key, default: []].append(item)
        guard consumers[key] == nil else { return }
        start(key)
    }

    private func start(_ key: String, after previous: Task<Void, Never>? = nil) {
        consumers[key] = Task { @MainActor in
            await previous?.value
            while !Task.isCancelled {
                guard var items = self.pending[key], !items.isEmpty else {
                    self.pending.removeValue(forKey: key)
                    self.consumers.removeValue(forKey: key)
                    return
                }
                let next = items.removeFirst()
                self.pending[key] = items
                await self.work(next)
            }
        }
    }

    /// Ends one key's queue. Work already started finishes; nothing queued after this runs.
    func cancel(_ key: String, keepingOrder: Bool = false) {
        pending.removeValue(forKey: key)
        guard let previous = consumers.removeValue(forKey: key) else { return }
        previous.cancel()
        // On a retained connection, an in-flight WebRTC description has to
        // finish before a returning peer can apply the next one.
        if keepingOrder { start(key, after: previous) }
    }

    func cancelAll() {
        pending = [:]
        for consumer in consumers.values { consumer.cancel() }
        consumers = [:]
    }
}
