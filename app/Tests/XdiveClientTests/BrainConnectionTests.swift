import Foundation
import Network
import Testing
@testable import XdiveClient

/// The line to the service stays open while the service hangs, so only its answers show that it's still there.
@MainActor @Suite struct BrainConnectionTests {
    /// A service of our own on a free port. It takes the line, and answers a ping or never says a word.
    private func service(answers: Bool) async throws -> (listener: NWListener, url: URL) {
        let socket = NWProtocolWebSocket.Options(), wire = NWParameters.tcp
        socket.autoReplyPing = answers
        wire.defaultProtocolStack.applicationProtocols.insert(socket, at: 0)
        wire.requiredInterfaceType = .loopback
        let listener = try NWListener(using: wire)
        listener.newConnectionHandler = { line in
            @Sendable func reads() { line.receiveMessage { _, _, _, error in if error == nil { reads() } } }
            line.start(queue: .global())
            reads()
        }
        listener.start(queue: .global())
        for _ in 0..<1000 where (listener.port?.rawValue ?? 0) == 0 { try await Task.sleep(for: .milliseconds(5)) }
        let port = try #require(listener.port).rawValue
        return (listener, try #require(URL(string: "ws://127.0.0.1:\(port)/v1/session")))
    }

    @Test(.timeLimit(.minutes(1))) func aServiceThatNoLongerAnswersCountsAsGone() async throws {
        let (listener, url) = try await service(answers: false)
        defer { listener.cancel() }
        let line = BrainConnection(url: url)
        line.asksEvery = 0.05
        var why: [String] = []
        line.onClose = { why.append($0) }
        line.connect()
        while why.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        try await Task.sleep(for: .milliseconds(300))
        #expect(why == ["the service stopped answering"] && !line.isOpen, "said once")
    }

    @Test(.timeLimit(.minutes(1))) func aServiceThatAnswersStays() async throws {
        let (listener, url) = try await service(answers: true)
        defer { listener.cancel() }
        let line = BrainConnection(url: url)
        line.asksEvery = 0.3  // on a busy Mac an answer takes a while
        var why: [String] = []
        line.onClose = { why.append($0) }
        line.connect()
        while line.asked < 10, why.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        #expect(why.isEmpty && line.isOpen)
        line.close()
        let asked = line.asked
        try await Task.sleep(for: .milliseconds(900))
        #expect(line.asked == asked, "a closed line asks nobody")
    }
}
