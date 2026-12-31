import Foundation
import XdiveCore

struct OmniUnitClient: Sendable {
    enum Mode: String, Encodable {
        case observeOnly = "observe_only"
        case proposeLeases = "propose_leases"
    }

    struct BindingScope: Encodable, Equatable, Sendable {
        let dynamics: DynamicsFrame.LeaseScope
        let sourceFeature: String

        private enum CodingKeys: String, CodingKey {
            case actor, track, surface
            case activityRef = "activity_ref"
            case grantRevision = "grant_revision"
            case sourceFeature = "source_feature"
        }

        func encode(to encoder: Encoder) throws {
            var values = encoder.container(keyedBy: CodingKeys.self)
            try values.encode(dynamics.actor, forKey: .actor)
            try values.encode(dynamics.track, forKey: .track)
            try values.encode(dynamics.surface, forKey: .surface)
            try values.encode(dynamics.activityRef, forKey: .activityRef)
            try values.encode(dynamics.grantRevision, forKey: .grantRevision)
            try values.encode(sourceFeature, forKey: .sourceFeature)
        }
    }

    struct Facts: Encodable {
        struct Point: Encodable {
            let x: Double
            let y: Double

            init(_ point: CGPoint) {
                x = point.x
                y = point.y
            }
        }

        struct Hand: Encodable {
            let index_tip: Point
            let thumb_tip: Point
            let wrist: Point
            let velocity: Point
        }

        struct EAR: Encodable {
            let left: Double
            let right: Double
        }

        let gaze: Point?
        let hand: Hand?
        let ear: EAR?
        struct Accessibility: Encodable, Sendable {
            let role: String
            let x: Double
            let y: Double
            let width: Double
            let height: Double
        }

        let target_window_id: UInt64?
        let ax: Accessibility?
        let binding_scope: BindingScope?

        init(_ frame: DynamicsFrame, targetWindowID: UInt64?, ax: Accessibility?, bindingScope: BindingScope?) {
            gaze = frame.face?.gazeScreenPoint.map(Point.init)
            hand = frame.hand.map { Hand(index_tip: Point($0.indexTip), thumb_tip: Point($0.thumbTip),
                                         wrist: Point($0.wrist), velocity: Point($0.velocity)) }
            ear = frame.face.map { EAR(left: $0.leftEAR, right: $0.rightEAR) }
            target_window_id = targetWindowID
            self.ax = ax
            binding_scope = bindingScope
        }
    }

    struct Receipt: Decodable {
        struct Lease: Decodable {
            let status: String
            let generation: UInt64?
        }

        let outcome: String
        let lease: Lease
    }

    private struct Reply: Decodable {
        let ok: Bool
        let receipt: Receipt
    }

    private struct LeaseReply: Decodable {
        let ok: Bool
        let snapshot: CompiledLeasesSnapshot

        init(from decoder: Decoder) throws {
            ok = try decoder.container(keyedBy: CodingKeys.self).decode(Bool.self, forKey: .ok)
            snapshot = try CompiledLeasesSnapshot(from: decoder)
        }

        private enum CodingKeys: String, CodingKey { case ok }
    }

    private struct Unit: Encodable {
        let session_round: UInt64
        let input_id: String
        let capture_start_ns: UInt64
        let capture_end_ns: UInt64
        let skew_ms: Double
        let mic_absent = true
        let composite_jpeg_b64: String
        let neutral_facts: Facts
        let mode: Mode
    }

    enum Failure: Error {
        case invalidEvidence
        case rejected
    }

    // The owner token and the composite may only go to this service on this Mac.
    private final class LocalOnly: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }

    private static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.httpShouldSetCookies = false
        configuration.connectionProxyDictionary = [:]
        return URLSession(configuration: configuration, delegate: LocalOnly(), delegateQueue: nil)
    }()

    static let port = 8765
    var send: (@Sendable (URLRequest) async throws -> (Data, URLResponse))? = nil

    func submit(_ image: DuplexFrameCompositor.Frame, round: UInt64, ownerToken: String,
                dynamics: DynamicsFrame, target: WindowPolicyTarget?, ax: Facts.Accessibility?,
                bindingScope: BindingScope? = nil, screenCaptureTime: UInt64? = nil) async throws -> Receipt {
        let skew = abs(image.cameraAcquisitionMs - image.screenAcquisitionMs)
        let endMs = max(image.cameraAcquisitionMs, image.screenAcquisitionMs)
        guard image.cameraAcquisitionMs == dynamics.timestampMs, skew <= DuplexFrameCompositor.maximumSkewMs,
              endMs >= 1_000, let end = UInt64(exactly: (endMs * 1_000_000).rounded(.down)) else {
            throw Failure.invalidEvidence
        }
        let unit = Unit(session_round: round, input_id: UUID().uuidString, capture_start_ns: end - 1_000_000_000,
                        capture_end_ns: end, skew_ms: skew, composite_jpeg_b64: image.jpeg.base64EncodedString(),
                        neutral_facts: Facts(dynamics, targetWindowID: target?.windowID, ax: ax, bindingScope: bindingScope),
                        mode: bindingScope == nil ? .observeOnly : .proposeLeases)
        var request = Self.request(path: "/v1/omni/unit", ownerToken: ownerToken)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(unit)
        let reply = try await response(Reply.self, to: request, screenCaptureTime: screenCaptureTime)
        guard reply.ok else { throw Failure.rejected }
        return reply.receipt
    }

    func leaseSnapshot(ownerToken: String) async throws -> CompiledLeasesSnapshot {
        let reply = try await response(LeaseReply.self, to: Self.request(path: "/v1/leases", ownerToken: ownerToken))
        guard reply.ok else { throw Failure.rejected }
        return reply.snapshot
    }

    private static func request(path: String, ownerToken: String) -> URLRequest {
        var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)\(path)")!, timeoutInterval: 6)
        request.setValue("Bearer \(ownerToken)", forHTTPHeaderField: "Authorization")
        return request
    }

    private func response<T: Decodable>(_ type: T.Type, to request: URLRequest, screenCaptureTime: UInt64? = nil) async throws -> T {
        let (data, response): (Data, URLResponse)
        if let send {
            (data, response) = try await send(request)
        } else if let screenCaptureTime {
            (data, response) = try await Self.sendScreenRequest(request, captured: screenCaptureTime)
        } else {
            (data, response) = try await Self.session.data(for: request)
        }
        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else { throw Failure.rejected }
        return try JSONDecoder().decode(type, from: data)
    }

    /// The local service may receive an already submitted request later. Only the synchronous
    /// URLSession task handoff is serialized with a Screens protection change.
    private static func sendScreenRequest(_ request: URLRequest, captured: UInt64) async throws -> (Data, URLResponse) {
        try Task.checkCancellation()
        let (results, completion) = AsyncThrowingStream<(Data, URLResponse), Error>.makeStream()
        let task = session.dataTask(with: request) { data, response, error in
            if let error { completion.finish(throwing: error) }
            else if let data, let response {
                completion.yield((data, response))
                completion.finish()
            } else { completion.finish(throwing: Failure.rejected) }
        }
        completion.onTermination = { _ in task.cancel() }
        guard OwnWindows.publishScreenCapture(at: captured, {
            task.resume()
            return true
        }) == true else {
            completion.finish()
            throw Failure.invalidEvidence
        }
        var result = results.makeAsyncIterator()
        guard let value = try await result.next() else { throw CancellationError() }
        return value
    }

}
