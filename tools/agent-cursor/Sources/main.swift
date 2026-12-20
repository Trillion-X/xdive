// agent-cursor: a click-through overlay that shows one named, customizable pointer per actor on the whole screen.
// Every actor (human, AI, script, raccoon) is treated identically. Reads one JSON object per line on stdin and
// writes "ready" to stdout once the overlay is up:
//   {"op":"point","agent":"xdive","x":412.0,"y":220.0,"text":"click 412,220"}            glide along a cubic Bézier curve to (x, y)
//   {"op":"text","agent":"xdive","text":"type hello"}                                    change the bubble without moving
//   {"op":"hide","agent":"xdive"}                                                        fade that actor's pointer out now
//   {"op":"style","agent":"xdive","preset":"chromatic-prism","skin":{"scale":1.2}}       customize shape, fill, trail, glow, label, scale
//   {"op":"group","agent":"Neon","groups":["builders","team-a"]}                         assign N×N visibility groups to an actor
//   {"op":"visibility","mode":"only","actors":["Neon"],"groups":["team-a"],"until":...}  filter visible cursors (all|none|only|hide|show)
// End of stdin quits the helper.
import AppKit
import Foundation

struct Message: Decodable {
    let op: String
    let id: String?
    let agent: String?
    let x: Double?
    let y: Double?
    let text: String?
    let colour: String?
    let preset: String?
    let skin: CursorSkinSpec?
    let groups: [String]?
    let actors: [String]?
    let mode: VisibilityMode?
    let until: Double?
    let persist: Bool?
    let idleTimeout: Double?
    let duration: Double?
    let rows: [Message]?

    private enum CodingKeys: String, CodingKey {
        case op, id, cursorId, cursor_id, agent, x, y, text, colour, color, preset, skin, groups, actors, mode, until, persist
        case idleTimeout, idle_timeout, duration, rows
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.op = try c.decodeIfPresent(String.self, forKey: .op) ?? "point"
        self.id = try c.decodeIfPresent(String.self, forKey: .id)
            ?? c.decodeIfPresent(String.self, forKey: .cursorId)
            ?? c.decodeIfPresent(String.self, forKey: .cursor_id)
        self.agent = try c.decodeIfPresent(String.self, forKey: .agent)
        self.x = try c.decodeIfPresent(Double.self, forKey: .x)
        self.y = try c.decodeIfPresent(Double.self, forKey: .y)
        self.text = try c.decodeIfPresent(String.self, forKey: .text)
        self.colour = try c.decodeIfPresent(String.self, forKey: .colour)
            ?? c.decodeIfPresent(String.self, forKey: .color)
        self.preset = try c.decodeIfPresent(String.self, forKey: .preset)
        self.skin = try c.decodeIfPresent(CursorSkinSpec.self, forKey: .skin)
        self.groups = try c.decodeIfPresent([String].self, forKey: .groups)
        self.actors = try c.decodeIfPresent([String].self, forKey: .actors)
        self.mode = try c.decodeIfPresent(VisibilityMode.self, forKey: .mode)
        self.until = try c.decodeIfPresent(Double.self, forKey: .until)
        self.persist = try c.decodeIfPresent(Bool.self, forKey: .persist)
        self.idleTimeout = try c.decodeIfPresent(Double.self, forKey: .idleTimeout)
            ?? c.decodeIfPresent(Double.self, forKey: .idle_timeout)
        self.duration = try c.decodeIfPresent(Double.self, forKey: .duration)
        self.rows = try c.decodeIfPresent([Message].self, forKey: .rows)
    }
}

let defaultActorName = "xdive"

let app = NSApplication.shared
app.setActivationPolicy(.accessory)
@MainActor let companion = MainActor.assumeIsolated { CursorCompanion() }

@MainActor func handle(_ message: Message) {
    let actor = message.agent ?? defaultActorName
    let cursorId = message.id ?? actor
    switch message.op {
    case "batch":
        for row in message.rows ?? [] {
            handle(row)
        }
    case "point":
        let point: CGPoint? = {
            guard let x = message.x, let y = message.y else { return nil }
            return CGPoint(x: x, y: y)
        }()
        companion.follow(
            id: cursorId,
            agent: actor,
            point: point,
            text: message.text ?? "",
            preset: message.preset,
            skin: message.skin,
            colourHex: message.colour,
            groups: message.groups,
            persist: message.persist,
            idleTimeout: message.idleTimeout,
            duration: message.duration
        )
    case "text":
        companion.follow(
            id: cursorId,
            agent: actor,
            point: nil,
            text: message.text ?? "",
            preset: message.preset,
            skin: message.skin,
            colourHex: message.colour,
            groups: message.groups,
            persist: message.persist,
            idleTimeout: message.idleTimeout
        )
    case "style":
        companion.style(
            id: cursorId,
            agent: actor,
            preset: message.preset,
            skin: message.skin,
            groups: message.groups,
            persist: message.persist,
            idleTimeout: message.idleTimeout
        )
    case "group":
        companion.setGroups(id: cursorId, groups: message.groups ?? [])
    case "visibility":
        guard let mode = message.mode else {
            FileHandle.standardError.write("agent-cursor: visibility op missing valid mode\n".data(using: .utf8)!)
            return
        }
        companion.setVisibility(
            mode: mode,
            actors: message.actors,
            groups: message.groups,
            until: message.until
        )
    case "hide":
        companion.dismiss(id: cursorId, after: 0.05)
    default:
        FileHandle.standardError.write("agent-cursor: unknown op \(message.op)\n".data(using: .utf8)!)
    }
}

DispatchQueue.global(qos: .userInitiated).async {
    let decoder = JSONDecoder()
    while let line = readLine() {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let data = trimmed.data(using: .utf8) else { continue }
        do {
            let message = try decoder.decode(Message.self, from: data)
            DispatchQueue.main.async { MainActor.assumeIsolated { handle(message) } }
        } catch {
            FileHandle.standardError.write("agent-cursor: bad line: \(error)\n".data(using: .utf8)!)
        }
    }
    DispatchQueue.main.async { NSApp.terminate(nil) }
}

print("ready")
fflush(stdout)
app.run()
