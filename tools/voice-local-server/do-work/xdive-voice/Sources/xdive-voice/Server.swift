import Foundation
import Network

struct Refusal: Error {
    let status: Int
    let why: String
}

/// The part of ../serve.mjs's HTTP interface that xdive uses, on this Mac only.
func serve(port: UInt16, speaker: Speaker) async throws {
    let parameters = NWParameters.tcp
    parameters.allowLocalEndpointReuse = true
    parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!)
    let listener = try NWListener(using: parameters)
    listener.newConnectionHandler = { connection in
        connection.start(queue: .global(qos: .userInitiated))
        read(connection, Data()) { head, body in
            Task {
                do {
                    let (type, data) = try await answer(head, body, speaker)
                    reply(connection, 200, type, data)
                } catch let failure as SynthesisBeforePlayback {
                    reply(connection, 500, "application/json", failure.receipt)
                } catch {
                    let refusal = error as? Refusal ?? Refusal(status: 500, why: "\(error)")
                    let data = (try? JSONSerialization.data(withJSONObject: refusal.status == 409
                        ? ["error": refusal.why, "error_code": refusal.why] : ["error": refusal.why])) ?? Data()
                    reply(connection, refusal.status, "application/json", data)
                }
            }
        }
    }
    try await withCheckedThrowingContinuation { (ended: CheckedContinuation<Void, Error>) in
        listener.stateUpdateHandler = { state in
            if case .failed(let error) = state {
                listener.stateUpdateHandler = nil
                ended.resume(throwing: error)
            }
        }
        listener.start(queue: .main)
    }
}

private func read(_ connection: NWConnection, _ sofar: Data, then: @escaping @Sendable (String, Data) -> Void) {
    connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { data, _, ended, error in
        let all = sofar + (data ?? Data())
        if let end = all.range(of: Data("\r\n\r\n".utf8)) {
            let head = String(decoding: all[..<end.lowerBound], as: UTF8.self)
            let length = header("content-length", head).flatMap(Int.init) ?? 0
            let body = all[end.upperBound...]
            if body.count >= length, length >= 0 { return then(head, Data(body.prefix(length))) }
        }
        guard error == nil, !ended, all.count < 1_000_000 else { return connection.cancel() }
        read(connection, all, then: then)
    }
}

private func header(_ name: String, _ head: String) -> String? {
    head.components(separatedBy: "\r\n").dropFirst()
        .first { $0.lowercased().hasPrefix(name + ":") }
        .map { $0.dropFirst(name.count + 1).trimmingCharacters(in: .whitespaces) }
}

private func reply(_ connection: NWConnection, _ status: Int, _ type: String, _ data: Data) {
    let head = "HTTP/1.1 \(status) \(status == 200 ? "OK" : "Refused")\r\nContent-Type: \(type)\r\n"
        + "Content-Length: \(data.count)\r\nConnection: close\r\n\r\n"
    connection.send(content: Data(head.utf8) + data, isComplete: true, completion: .contentProcessed { _ in connection.cancel() })
}

func answer(_ head: String, _ body: Data, _ speaker: Speaker) async throws -> (String, Data) {
    // A web page can send requests here too. It always names itself, and a page on another name for this Mac shows in Host.
    let host = header("host", head)?.components(separatedBy: ":").first ?? ""
    guard header("origin", head) == nil, ["127.0.0.1", "localhost"].contains(host) else {
        throw Refusal(status: 403, why: "only programs on this Mac may ask")
    }
    let ask = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] ?? [:]
    func json(_ object: [String: Any]) throws -> (String, Data) {
        ("application/json", try JSONSerialization.data(withJSONObject: object))
    }
    func number(_ name: String, _ otherwise: Double, _ range: ClosedRange<Double>) -> Double {
        min(range.upperBound, max(range.lowerBound, (ask[name] as? NSNumber)?.doubleValue ?? otherwise))
    }
    func line() throws -> (text: String, voice: String, speed: Float) {
        let text = (ask["input"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { throw Refusal(status: 400, why: "`input` holds no words") }
        let asked = ask["voice"] as? String
        guard let voice = Voices.named(asked) else { throw Refusal(status: 400, why: "there is no voice \(asked ?? "")") }
        return (text, voice, Float(number("speed", 1, 0.5...2)))
    }

    switch head.components(separatedBy: " ").prefix(2).joined(separator: " ") {
    case "GET /health":
        return try json(["status": "ok"])
    case "GET /v1/audio/voices":
        return try json(Voices.json)
    case "GET /v1/audio/devices", "GET /v1/audio/devices?fresh=1":
        return try json(speaker.status(devices: true))
    case "GET /v1/audio/playback":
        return try json(speaker.status())
    case "PUT /v1/audio/route":
        let selection = try Selection(ask)
        guard selection.explicit else { throw Refusal(status: 400, why: "target_uid is required") }
        try speaker.pin(selection.uid)
        return try json(speaker.status())
    case "POST /v1/audio/say":
        let (text, voice, speed) = try line()
        let selection = try Selection(ask)
        return ("application/json", try await speaker.say(text, voice: voice, speed: speed, volume: Float(number("volume", 1, 0...1)),
                                                          whileListening: ask["while_listening"] as? Bool == true, selection: selection))
    case "POST /v1/audio/ready":
        let (text, voice, speed) = try line()
        await speaker.makeReady(text, voice: voice, speed: speed)
        return try json(["ok": true])
    case "POST /v1/audio/speech":
        let (text, voice, speed) = try line()
        guard ["wav", nil].contains(ask["response_format"] as? String) else {
            throw Refusal(status: 400, why: "only wav is made")
        }
        return ("audio/wav", try await speaker.wav(text, voice: voice, speed: speed))
    case "POST /v1/audio/stop":
        await speaker.stop(fade: number("fade_out_ms", 0, 0...300) / 1000)
        return try json(["stopped": true])
    case "POST /v1/audio/volume":
        speaker.setVolume(Float(number("volume", 1, 0...1)))
        return try json(["ok": true])
    default:
        throw Refusal(status: 404, why: "not here")
    }
}
