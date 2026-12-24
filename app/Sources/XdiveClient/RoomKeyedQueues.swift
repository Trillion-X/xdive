import Foundation

/// One ordered queue per key. Work for one key runs in the order it was submitted, and each key's queue runs
/// beside the others, so a slow key (a slow post to one person) delays nobody else.
@MainActor
final class RoomKeyedQueues<Item: Sendable> {
    private var queues: [String: AsyncStream<Item>.Continuation] = [:]
    private var consumers: [String: Task<Void, Never>] = [:]
    private let work: @MainActor @Sendable (Item) async -> Void

    init(work: @escaping @MainActor @Sendable (Item) async -> Void) {
        self.work = work
    }

    /// Queues an item for a key, starting that key's queue the first time it is used.
    func submit(_ item: Item, key: String) {
        if let queue = queues[key] {
            queue.yield(item)
            return
        }
        let (stream, continuation) = AsyncStream.makeStream(of: Item.self)
        queues[key] = continuation
        let work = self.work
        consumers[key] = Task { @MainActor in
            for await next in stream {
                if Task.isCancelled { return }
                await work(next)
            }
        }
        continuation.yield(item)
    }

    /// Ends one key's queue. Work already started finishes; nothing queued after this runs.
    func cancel(_ key: String) {
        queues.removeValue(forKey: key)?.finish()
        consumers.removeValue(forKey: key)?.cancel()
    }

    func cancelAll() {
        for queue in queues.values { queue.finish() }
        for consumer in consumers.values { consumer.cancel() }
        queues = [:]
        consumers = [:]
    }
}
