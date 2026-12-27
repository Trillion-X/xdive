import CoreGraphics
import Foundation
import enum XdiveCore.RoomDataSeal
import XdiveRoomKit

/// What the others in a friend's room point at and draw, for whoever watches from this Mac. The sender is always the person
/// whose checked connection a message came on. Their name comes from the room's list, never from the message.
@MainActor
public final class RoomOthers: ObservableObject {
    public struct Line: Equatable, Identifiable {
        public let id: String
        public let from: String
        public let surfaceID: String
        /// 0 to 1 across the picture, Y down.
        public let points: [CGPoint]
        /// `#RRGGBB`
        public let colour: String
    }

    struct Person {
        var name: String?
        var mayPoint: Bool
        /// The lasting key they proved on this connection. A yes that is kept belongs to it, never to a name.
        var key: String?
    }

    @Published public private(set) var lines: [Line] = []
    /// Everybody's cursors. Each shared screen has its own place on their desk (`place(of:)`).
    public let cursors = LiveCursors(see: nil)
    var people: [String: Person] = [:] { didSet { peopleChanged() } }
    var peopleChanged: () -> Void = {}
    private var places: [String: CGRect] = [:]

    // MARK: Which screen

    /// The shared screens there are now. A new one gets a place of its own, far from the others.
    /// This Mac's own screens in the room. What is pointed at there is not on a friend's picture.
    var mine: Set<String> = []

    func screens(_ screens: [RoomScreen]) {
        for screen in screens {
            let size = screen.size ?? CGSize(width: 16, height: 10)
            let left = places[screen.surfaceID]?.minX ?? CGFloat(places.count) * 10_000
            places[screen.surfaceID] = CGRect(x: left, y: 0, width: 1600, height: (1600 * size.height / max(1, size.width)).rounded())
        }
        let here = Set(screens.map(\.surfaceID))
        places = places.filter { here.contains($0.key) }
        cursors.saw(CursorDesk(screens: places.values.map { .init(bounds: $0, free: $0) }), now: BuddyModel.now)
    }

    public func place(of surfaceID: String) -> CGRect { places[surfaceID] ?? .zero }

    /// A browser names its screen differently in its messages than in its picture. With one screen there is no doubt.
    private func shown(_ named: Any?) -> String? {
        if let named = named as? String {
            if places[named] != nil { return named }
            if mine.contains(named) { return nil }
        }
        return places.count == 1 ? places.keys.first : nil
    }

    // MARK: What arrives

    func heard(_ wire: String, from sender: String, roomID: String, key: Data) {
        guard people[sender]?.mayPoint == true, let message = Self.open(wire, roomID: roomID, key: key) else { return }
        if message["type"] as? String == "overlay.event", let event = message["event"] as? [String: Any] {
            take(event, from: sender)
        } else if message["channel"] as? String == "sl", message["event_type"] as? String == "mark:operation",
                  let payload = message["payload"] as? [String: Any], payload["coord_space"] as? String == "picture-norm-v1",
                  let mark = payload["operation"] as? [String: Any] {
            takeMark(mark, on: message["surface_id"], from: sender)
        }
    }

    /// What a sealed message says. nil when it was not locked with this room's key.
    static func open(_ wire: String, roomID: String, key: Data) -> [String: Any]? {
        guard let sealed = object(Data(wire.utf8))?["envelope"] as? [String: Any],
              let data = try? JSONSerialization.data(withJSONObject: sealed),
              let envelope = try? JSONDecoder().decode(RoomDataSeal.Envelope.self, from: data),
              let plain = try? RoomDataSeal.open(envelope, keyData: key, roomID: roomID) else { return nil }
        return object(plain)
    }

    private func take(_ event: [String: Any], from sender: String) {
        // Somebody may speak for their own AIs, and never for another person here.
        let named = event["actor_id"] as? String ?? sender, isPerson = named == sender
        guard isPerson || people[named] == nil, let surface = shown(event["surface_id"]) else { return }
        func at(_ u: String, _ v: String) -> CGPoint? { Self.point(event[u], event[v]) }
        let id = event["item_id"] as? String ?? ""
        var points: [CGPoint] = []
        switch event["kind"] as? String {
        case "cursor":
            guard let tip = at("u", "v") else { return }
            let place = place(of: surface)
            cursors.show(SharedCursor(
                id: named, name: isPerson ? people[sender]?.name ?? "Guest" : event["display_name"] as? String ?? "AI", whose: sender,
                isPerson: isPerson, colour: Self.colour(event["color"]),
                tip: CGPoint(x: place.minX + tip.x * place.width, y: place.minY + tip.y * place.height),
                state: (event["state"] as? String).flatMap(ActorAvatarStatus.init) ?? .idle, say: event["say"] as? String ?? "",
                did: CursorDid(event["did"]).map { .init(what: $0.what, run: $0.run) }, gone: event["gone"] as? Bool ?? false))
            keepMoving()
            return
        case "erase":
            lines.removeAll { $0.id == "\(sender)/\(id)" }
            return
        case "clear":
            lines.removeAll { $0.from == sender }
            return
        case "stroke":
            points = (event["points"] as? [[String: Any]] ?? []).compactMap { Self.point($0["u"], $0["v"]) }
        case "line", "arrow":
            points = [at("u1", "v1"), at("u2", "v2")].compactMap { $0 }
        case "box":
            guard let from = at("u", "v"), let w = event["w_norm"] as? Double, let h = event["h_norm"] as? Double else { return }
            points = [(0, 0), (w, 0), (w, h), (0, h), (0, 0)].map { CGPoint(x: from.x + $0.0, y: from.y + $0.1) }
        case "circle":
            guard let middle = at("u", "v") else { return }
            // The size is a part of the picture's shorter side.
            let place = place(of: surface), radius = (event["radius_norm"] as? Double ?? 0.04) * min(place.width, place.height)
            points = (0...32).map {
                let turn = Double($0) / 32 * 2 * .pi
                return CGPoint(x: middle.x + cos(turn) * radius / place.width, y: middle.y + sin(turn) * radius / place.height)
            }
        default:
            return
        }
        add(Line(id: "\(sender)/\(id)", from: sender, surfaceID: surface, points: points, colour: Self.colour(event["color"])))
    }

    /// A line from the page's own pen, or its eraser, which names each path of a mark as `<mark>:set:<number>`.
    private func takeMark(_ mark: [String: Any], on named: Any?, from sender: String) {
        let body = mark["body"] as? [String: Any] ?? [:]
        for hidden in (body["effects"] as? [String: Any])?["hide_refs"] as? [String] ?? [] {
            let id = "\(sender)/\(hidden)"
            lines.removeAll { $0.id == id || $0.id.hasPrefix("\(id):set:") }
        }
        guard let id = mark["id"] as? String, let surface = shown(named) else { return }
        for (number, set) in (body["coordinate_sets"] as? [[String: Any]] ?? []).enumerated() {
            let points = (set["points"] as? [[String: Any]] ?? []).compactMap { point -> CGPoint? in
                guard let values = point["values"] as? [Any], values.count >= 2 else { return nil }
                return Self.point(values[0], values[1])
            }
            add(Line(id: "\(sender)/\(id):set:\(number)", from: sender, surfaceID: surface, points: points,
                     colour: Self.colour((body["style"] as? [String: Any])?["stroke"])))
        }
    }

    private func add(_ line: Line) {
        guard line.points.count > 1, !lines.contains(where: { $0.id == line.id }) else { return }
        lines.append(line)
    }

    /// They left: their cursor and their AIs' go, their lines stay. Removed: everything of theirs goes.
    func gone(_ person: String, removed: Bool) {
        cursors.forget(person)
        keepMoving()
        if removed { lines.removeAll { $0.from == person } }
    }

    func clear() {
        (people, lines, places, mine) = ([:], [], [:], [])
        cursors.forget()
        keepMoving()
    }

    // MARK: Moving

    private var ticker: Timer?
    private var stepsLeft = 0

    /// The cursors glide for two seconds after each change. When nothing changes, nothing runs. It counts steps: on a busy Mac
    /// they come late, and after two seconds by the clock somebody who left could still stand there, for good.
    private func keepMoving() {
        stepsLeft = 120
        guard ticker == nil else { return }
        let timer = Timer(timeInterval: 1.0 / 60, repeats: true) { _ in MainActor.assumeIsolated { self.move() } }
        RunLoop.main.add(timer, forMode: .common)
        ticker = timer
    }

    private func move() {
        // No pointer of this Mac is on their desk.
        cursors.step(pointer: CGPoint(x: -100_000, y: -100_000))
        stepsLeft -= 1
        guard stepsLeft <= 0 else { return }
        ticker?.invalidate()
        ticker = nil
    }

    // MARK: Reading

    private static func object(_ data: Data) -> [String: Any]? { (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] }

    private static func point(_ u: Any?, _ v: Any?) -> CGPoint? {
        guard let u = u as? Double, let v = v as? Double, u.isFinite, v.isFinite else { return nil }
        return CGPoint(x: min(1, max(0, u)), y: min(1, max(0, v)))
    }

    private static func colour(_ value: Any?) -> String {
        guard let text = value as? String, text.count == 7, text.hasPrefix("#"), Int(text.dropFirst(), radix: 16) != nil else { return "#FF1D1D" }
        return text
    }
}
