import Foundation
#if canImport(FoundationModels)
import FoundationModels
#endif

private final class Said: @unchecked Sendable { var text = "" }
private let lock = NSLock()
/// The session that has read its page already, so it answers sooner.
nonisolated(unsafe) private var prepared: (page: String, session: Any)?

/// What the small language model that is built into macOS 26 and later says to these words, after it has read the page.
/// Without words it only gets ready for that page. Gives back how many bytes it wrote, or 0: nothing to say, no such model, or it took too long.
@_cdecl("xdive_mac_model_say")
public func xdive_mac_model_say(_ page: UnsafePointer<CChar>?, _ words: UnsafePointer<CChar>?, _ out: UnsafeMutablePointer<CChar>?, _ room: Int32) -> Int32 {
    #if canImport(FoundationModels)
    guard #available(macOS 26.0, *), let page, let words, let out, room > 1, case .available = SystemLanguageModel.default.availability else { return 0 }
    let text = String(cString: page), prompt = String(cString: words)
    let session = lock.withLock {
        defer { prepared = nil }
        return prepared.flatMap { $0.page == text ? $0.session as? LanguageModelSession : nil } ?? LanguageModelSession(instructions: text)
    }
    if prompt.isEmpty {
        session.prewarm()
        lock.withLock { prepared = (text, session) }
        return 0
    }
    let said = Said(), isOver = DispatchSemaphore(value: 0)
    let thinks = Task.detached(priority: .userInitiated) {
        said.text = (try? await session.respond(to: prompt, options: GenerationOptions(sampling: .greedy, maximumResponseTokens: 30)).content) ?? ""
        isOver.signal()
    }
    guard isOver.wait(timeout: .now() + 5) == .success else {
        thinks.cancel()
        return 0
    }
    let bytes = Array(said.text.utf8.prefix(Int(room) - 1))
    out.withMemoryRebound(to: UInt8.self, capacity: bytes.count + 1) { $0.update(from: bytes + [0], count: bytes.count + 1) }
    return Int32(bytes.count)
    #else
    return 0
    #endif
}
