import Foundation
import XdiveCore

/// One WebSocket to the brain (`/v1/session`). Text frames are JSON
/// envelopes, binary frames are media. Callbacks arrive on the main queue.
public final class BrainConnection: NSObject, URLSessionWebSocketDelegate {
    public let url: URL
    public var onEvent: ((Envelope) -> Void)?
    public var onMedia: ((MediaFrame) -> Void)?
    public var onOpen: (() -> Void)?
    public var onClose: ((String) -> Void)?
    var task: URLSessionWebSocketTask?
    lazy var session = URLSession(configuration: .ephemeral, delegate: self, delegateQueue: nil)
    public private(set) var isOpen = false
    public private(set) var sentFrames = 0
    public private(set) var sentEvents = 0

    /// A service that hangs keeps its line open. So it's asked again and again whether it's still there, and counts as gone when it hasn't said a
    /// thing for `patience` questions in a row. That is a minute and a half: while it loads what it hears with, it may be silent for half a minute.
    var asksEvery: TimeInterval = 15
    let patience = 6
    private(set) var asked = 0
    private var unanswered = 0
    private var asking: Timer?

    public init(url: URL) { self.url = url }

    public func connect() {
        let t = session.webSocketTask(with: url)
        t.maximumMessageSize = 32 << 20  // a 12 MB picture written as text is just over 16
        task = t
        t.resume()
        receive()
    }

    /// On the main queue, like everything that counts the answers.
    private func startAsking() {
        asking?.invalidate()
        unanswered = 0
        let timer = Timer(timeInterval: asksEvery, repeats: true) { [weak self] timer in
            guard let self, self.isOpen, let task = self.task else { return timer.invalidate() }
            guard self.unanswered < self.patience else {
                timer.invalidate()
                self.closed("the service stopped answering")
                return task.cancel()
            }
            (self.unanswered, self.asked) = (self.unanswered + 1, self.asked + 1)
            task.sendPing { [weak self] error in
                if error == nil { DispatchQueue.main.async { self?.unanswered = 0 } }
            }
        }
        asking = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    public func close() {
        task?.cancel(with: .normalClosure, reason: nil)
        isOpen = false
    }

    /// Tests read outgoing events here (no socket needed).
    var sentTap: ((Envelope) -> Void)?

    public func send(_ env: Envelope) {
        guard let text = try? env.encoded() else { return }
        sentEvents += 1
        sentTap?(env)
        task?.send(.string(text)) { [weak self] err in
            if let err { self?.closed("send failed: \(err.localizedDescription)") }
        }
    }

    public func send(media: MediaFrame) {
        sentFrames += 1
        task?.send(.data(media.encoded())) { [weak self] err in
            if let err { self?.closed("send failed: \(err.localizedDescription)") }
        }
    }

    func receive() {
        task?.receive { [weak self] result in
            guard let self else { return }
            switch result {
            case .failure(let e):
                self.closed(e.localizedDescription)
            case .success(let msg):
                DispatchQueue.main.async { self.unanswered = 0 }
                if case .string(let s) = msg, let env = try? Envelope.decode(s) {
                    DispatchQueue.main.async { self.onEvent?(env) }
                } else if case .data(let d) = msg, let m = try? MediaFrame.decode(d) {
                    DispatchQueue.main.async { self.onMedia?(m) }
                }
                self.receive()
            }
        }
    }

    func closed(_ why: String) {
        guard isOpen || task != nil else { return }
        isOpen = false
        task = nil
        DispatchQueue.main.async { self.onClose?(why) }
    }

    public func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask, didOpenWithProtocol protocol: String?) {
        isOpen = true
        DispatchQueue.main.async {
            self.startAsking()
            self.onOpen?()
        }
    }

    public func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask,
                           didCloseWith closeCode: URLSessionWebSocketTask.CloseCode, reason: Data?)
    {
        let r = reason.map { String(decoding: $0, as: UTF8.self) } ?? ""
        closed("closed (\(closeCode.rawValue))\(r.isEmpty ? "" : ": " + r)")
    }
}
