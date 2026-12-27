import AppKit
import XdiveClient

/// What moments ask of the cursors (`cursor.size`, `cursor.parts` …), as the choices the cursors know.
@MainActor enum MomentCursors {
    /// One value is for everybody, `{"Juno": 3, "group:night": 0.5}` for each of them. What can't be read is left out.
    static func choices(_ asked: [String: Any], on given: CGRect? = nil) -> [String: CursorSettings.Choice] {
        let screen = given ?? screenOfThePointer
        var fields: [String: [String: Any]] = [:]
        for (name, value) in asked where name.hasPrefix("cursor.") {
            let field = String(name.dropFirst(7))
            var each = value as? [String: Any]
            // The motions of everybody are fields too: `{"finished": "cheer"}`.
            if field == "moves", each?.values.contains(where: { $0 is String }) == true { each = nil }
            for (who, wish) in each ?? [CursorSettings.everybody: value] {
                var read: Any? = wish
                if field == "place" { read = point(wish, on: screen) }
                fields[who, default: [:]][field] = read
            }
        }
        return fields.compactMapValues { fields in
            guard !fields.isEmpty, JSONSerialization.isValidJSONObject(fields), let data = try? JSONSerialization.data(withJSONObject: fields) else { return nil }
            return try? JSONDecoder().decode(CursorSettings.Choice.self, from: data)
        }
    }

    /// Shares of the screen, or the middle of a place with a name, in the points all screens share.
    private static func point(_ place: Any, on screen: CGRect) -> [Double]? {
        var shares = place as? [Double]
        if let name = place as? String, let box = ((Moments.rows["places"] as? [String: [String: Any]])?[name]?["box"] as? [Double]), box.count == 4 {
            shares = [box[0] + box[2] / 2, box[1] + box[3] / 2]
        }
        guard let shares, shares.count == 2 else { return nil }
        return [screen.minX + shares[0] * screen.width, screen.minY + shares[1] * screen.height]
    }

    /// Where moments play. Counted from the top left of the main one, as the cursors do.
    static var screenOfThePointer: CGRect {
        let screens = NSScreen.screens
        guard let main = screens.first?.frame, let frame = (screens.first { NSMouseInRect(NSEvent.mouseLocation, $0.frame, false) } ?? screens.first)?.frame else { return .zero }
        return CGRect(x: frame.minX, y: main.maxY - frame.maxY, width: frame.width, height: frame.height)
    }
}
