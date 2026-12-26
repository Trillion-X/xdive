import Foundation

/// Saves what can change faster than it's kept, like a slider: one after the other, and of those that wait only the newest.
/// So each has to carry everything the ones before it carried. What isn't kept goes back to the last value that was.
@MainActor final class SavesInOrder {
    private var last: Task<Void, Never>?
    private var newest = 0
    private var backs: [(number: Int, back: @MainActor () -> Void)] = []

    nonisolated init() {}

    func save(back: @escaping @MainActor () -> Void, _ keep: @escaping @MainActor () async -> Bool) {
        newest += 1
        let (number, before) = (newest, last)
        backs.append((number, back))
        last = Task {
            await before?.value
            guard number == newest else { return }
            if await keep() {
                backs.removeAll { $0.number <= number }
            } else if number == newest {
                backs.reversed().forEach { $0.back() }
                backs = []
            }
        }
    }
}
