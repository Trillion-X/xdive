import Foundation

/// Prompt builder and action parser for on-device screenshot-to-action vision models
/// (`LFM3-VL-2B-MobileAgent`, `LFM2.5-VL-450M-MobileAgent`, `MAI-UI-2B`, and compatible
/// normalized `[0, 1000]` JSON mobile-agent fine-tunes).
///
/// Pure Foundation — zero platform or vendor lock-in, 100% unit-testable on macOS and iOS.
public enum MobileAgentActionParser {
    public static let mediaMarker = "<__media__>"
    public static let maxHistorySteps = 8

    /// Canonical compact mobile-agent system prompt aligned with `LFM3-VL-2B-MobileAgent`
    /// (`train/agent_format.py` `SYSTEM_PROMPT`).
    public static let systemPrompt = """
    You are a phone-use agent operating a smartphone to complete the user's goal.
    Each turn you see the goal, your previous steps, and the current screenshot. Reply with ONE next action as JSON.
    Coordinates are integers normalized to 0-1000 (x from left, y from top) of the screenshot.
    Actions:
    {"action_type":"click","point_2d":[x,y]}
    {"action_type":"long_press","point_2d":[x,y]}
    {"action_type":"input_text","text":"..."}  (types into the focused field)
    {"action_type":"scroll","direction":"up|down|left|right"}  (down = reveal content below)
    {"action_type":"open_app","app_name":"..."}
    {"action_type":"navigate_back"}
    {"action_type":"navigate_home"}
    {"action_type":"keyboard_enter"}
    {"action_type":"wait"}
    {"action_type":"answer","text":"..."}  (reply to a question about the screen)
    {"action_type":"status","goal_status":"complete|infeasible"}  (finish the task)
    """

    /// Builds the user turn text containing `<__media__>` for `libmtmd` image injection.
    public static func userPrompt(for request: ModelRequest) -> String {
        var lines: [String] = []
        lines.append(mediaMarker)
        lines.append("Goal: \(request.instruction)")
        lines.append("Previous steps:")
        let recent = request.history.suffix(maxHistorySteps)
        if recent.isEmpty {
            lines.append("None")
        } else {
            let startIdx = max(1, request.history.count - recent.count + 1)
            for (offset, step) in recent.enumerated() {
                let idx = startIdx + offset
                let actJSON = compactActionSummary(step.action, width: request.observation.width, height: request.observation.height)
                if step.outcome.isEmpty || step.outcome == "ok" {
                    lines.append("\(idx). \(actJSON)")
                } else {
                    lines.append("\(idx). \(actJSON) (\(step.outcome))")
                }
            }
        }
        lines.append("What is the next action?")
        return lines.joined(separator: "\n")
    }

    /// Parses one model reply (with optional `<think>...</think>` prefix or markdown fences)
    /// into one or more xDive `Action` values scaled to screen points (`width` x `height`).
    public static func parseActions(
        from rawReply: String,
        screenWidth: Double,
        screenHeight: Double
    ) -> [Action] {
        let cleaned = stripThinkBlock(rawReply)
        guard let dict = extractFirstJSONObject(from: cleaned) else {
            // Fallback: try Stardive line-format actions if a general-purpose VLM replied with lines.
            var lineParser = ActionLineParser()
            var actions = lineParser.feed(cleaned)
            actions.append(contentsOf: lineParser.finish())
            return actions.map { ModelCoordinates.normalized1000.toScreen($0, width: screenWidth, height: screenHeight) }
        }

        let rawType = (
            (dict["action_type"] as? String)
            ?? (dict["action"] as? String)
            ?? (dict["type"] as? String)
            ?? ""
        )
        .trimmingCharacters(in: .whitespacesAndNewlines)
        .lowercased()

        switch rawType {
        case "click", "tap", "long_press", "longpress":
            if let point = extractNormalizedPoint(from: dict) {
                let x = clamp01(point.x / 1000.0) * screenWidth
                let y = clamp01(point.y / 1000.0) * screenHeight
                return [.tapPoint(x: x, y: y)]
            }
            return []

        case "input_text", "type", "type_text":
            let text = (dict["text"] as? String) ?? (dict["content"] as? String) ?? ""
            guard !text.isEmpty else { return [] }
            let submit = (dict["press_enter"] as? Bool) ?? false
            return submit ? [.type(text: text), .enter] : [.type(text: text)]

        case "scroll", "swipe":
            let rawDir = ((dict["direction"] as? String) ?? "down").lowercased()
            // MobileAgent `scroll down` reveals content below (i.e. finger drags up on screen);
            // `DeviceHubPhoneDriver.swipe(.down)` already maps to scrolling down cleanly.
            let dir: SwipeDirection
            switch rawDir {
            case "up": dir = .up
            case "left": dir = .left
            case "right": dir = .right
            default: dir = .down
            }
            return [.swipe(dir)]

        case "open_app", "open", "launch_app":
            let app = ((dict["app_name"] as? String) ?? (dict["app"] as? String) ?? (dict["text"] as? String) ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !app.isEmpty else { return [] }
            return [.open(app: app)]

        case "navigate_home", "home":
            return [.home]

        case "navigate_back", "back":
            // iOS has no hardware Back button; edge-swipe right navigates back in standard iOS navigation stacks.
            return [.swipe(.right)]

        case "keyboard_enter", "enter", "press_enter":
            return [.enter]

        case "wait", "sleep":
            let seconds = (dict["seconds"] as? Double) ?? 1.5
            return [.wait(seconds: max(0.3, min(seconds, 5.0)))]

        case "answer", "say":
            let text = ((dict["text"] as? String) ?? (dict["answer"] as? String) ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if text.isEmpty {
                return [.done(summary: "Done")]
            }
            return [.say(text: text), .done(summary: text)]

        case "status", "done", "terminate", "finish":
            let goalStatus = ((dict["goal_status"] as? String) ?? (dict["status"] as? String) ?? "complete").lowercased()
            let text = ((dict["text"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if goalStatus == "infeasible" || goalStatus == "fail" || goalStatus == "failed" {
                let msg = text.isEmpty ? "Could not complete that on this screen." : text
                return [.say(text: msg), .done(summary: msg)]
            }
            return [.done(summary: text.isEmpty ? "Done" : text)]

        default:
            return []
        }
    }

    // MARK: - Helpers

    static func stripThinkBlock(_ text: String) -> String {
        if let endRange = text.range(of: "</think>", options: .caseInsensitive) {
            return String(text[endRange.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func extractFirstJSONObject(from text: String) -> [String: Any]? {
        guard let start = text.firstIndex(of: "{") else { return nil }
        var depth = 0
        var inString = false
        var escaped = false
        var end: String.Index?

        var idx = start
        while idx < text.endIndex {
            let ch = text[idx]
            if inString {
                if escaped {
                    escaped = false
                } else if ch == "\\" {
                    escaped = true
                } else if ch == "\"" {
                    inString = false
                }
            } else {
                if ch == "\"" {
                    inString = true
                } else if ch == "{" {
                    depth += 1
                } else if ch == "}" {
                    depth -= 1
                    if depth == 0 {
                        end = idx
                        break
                    }
                }
            }
            idx = text.index(after: idx)
        }

        guard let end else { return nil }
        let slice = String(text[start...end])
        guard let data = slice.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        return obj
    }

    private static func extractNormalizedPoint(from dict: [String: Any]) -> (x: Double, y: Double)? {
        for key in ["point_2d", "coordinate", "coordinates", "point"] {
            if let arr = dict[key] as? [Any], arr.count >= 2,
               let x = toDouble(arr[0]), let y = toDouble(arr[1]) {
                return (x, y)
            }
        }
        if let x = toDouble(dict["x"]), let y = toDouble(dict["y"]) {
            return (x, y)
        }
        return nil
    }

    private static func toDouble(_ value: Any?) -> Double? {
        if let d = value as? Double { return d }
        if let i = value as? Int { return Double(i) }
        if let n = value as? NSNumber { return n.doubleValue }
        if let s = value as? String { return Double(s.trimmingCharacters(in: .whitespacesAndNewlines)) }
        return nil
    }

    private static func clamp01(_ value: Double) -> Double {
        max(0.0, min(1.0, value))
    }

    private static func compactActionSummary(_ action: Action, width: Double, height: Double) -> String {
        switch action {
        case .tapPoint(let x, let y):
            let nx = width > 0 ? Int((x / width * 1000.0).rounded()) : Int(x.rounded())
            let ny = height > 0 ? Int((y / height * 1000.0).rounded()) : Int(y.rounded())
            return "{\"action_type\":\"click\",\"point_2d\":[\(nx),\(ny)]}"
        case .tap(let idx):
            return "{\"action_type\":\"click\",\"element\":\(idx)}"
        case .type(let text):
            let escaped = text.replacingOccurrences(of: "\"", with: "\\\"")
            return "{\"action_type\":\"input_text\",\"text\":\"\(escaped)\"}"
        case .enter:
            return "{\"action_type\":\"keyboard_enter\"}"
        case .swipe(let dir):
            return "{\"action_type\":\"scroll\",\"direction\":\"\(dir.rawValue)\"}"
        case .home:
            return "{\"action_type\":\"navigate_home\"}"
        case .open(let app):
            let escaped = app.replacingOccurrences(of: "\"", with: "\\\"")
            return "{\"action_type\":\"open_app\",\"app_name\":\"\(escaped)\"}"
        case .wait:
            return "{\"action_type\":\"wait\"}"
        case .confirm(let what):
            return "confirm(\(what))"
        case .say(let text):
            return "say(\(text))"
        case .done(let summary):
            return "{\"action_type\":\"status\",\"goal_status\":\"complete\",\"text\":\"\(summary)\"}"
        }
    }
}
