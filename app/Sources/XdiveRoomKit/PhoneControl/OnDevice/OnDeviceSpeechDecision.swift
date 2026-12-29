import Foundation

/// Resolves straightforward spoken taps against the screen before asking the vision model.
/// Only a final transcript can authorize a local tap. An unfinished one always asks for more speech.
enum OnDeviceSpeechDecision {
    static func actions(for request: ModelRequest) -> [Action]? {
        if request.sentenceUnfinished { return [.wait(seconds: 0)] }
        // Corrections and multi-step turns need the surrounding context in the vision model.
        guard request.history.isEmpty, !request.instruction.contains(where: \.isNewline) else { return nil }
        var words = Transcript.words(request.instruction)[...]
        guard let verb = words.popFirst(), verb == "tap" || verb == "press" else { return nil }
        if words.first == "the" { words = words.dropFirst() }

        let hasPosition = words.count >= 3 && words.suffix(3).prefix(2).elementsEqual(["on", "the"])
        let position = hasPosition ? words.last.flatMap(Direction.init(rawValue:)) : nil
        let label = position == nil ? words : words.dropLast(3)
        guard !label.isEmpty else { return nil }

        var observation = request.observation
        let usingImage = observation.elements.isEmpty
        #if os(iOS) || os(macOS)
        if usingImage, let jpeg = observation.jpeg {
            observation.elements = ScreenTextReading.elements(in: jpeg, width: observation.width, height: observation.height)
        }
        #endif

        guard observation.width.isFinite, observation.width > 0,
              observation.height.isFinite, observation.height > 0 else { return nil }
        let visible = observation.elements.filter { element in
            element.width > 0 && element.height > 0
                && (0...observation.width).contains(element.centerX)
                && (0...observation.height).contains(element.centerY)
        }
        func matching(_ name: ArraySlice<String>) -> [ScreenElement] {
            let exact = visible.filter { Transcript.words($0.label).elementsEqual(name) }
            let controls = exact.filter { $0.kind != "StaticText" }
            if !controls.isEmpty { return controls }
            if name.last == "button", name.count > 1 {
                return visible.filter {
                    ($0.kind == "Text" || $0.kind.hasSuffix("Button"))
                        && Transcript.words($0.label).elementsEqual(name.dropLast())
                }
            }
            return []
        }

        let matches = matching(label)
        let candidates = position.map { side in matches.filter { side.contains($0, on: observation) } } ?? matches
        if candidates.isEmpty, matches.count > 1 { return clarification }
        if candidates.isEmpty {
            let danglingPosition = words.suffix(2).elementsEqual(["on", "the"])
            return danglingPosition && matching(words.dropLast(2)).count > 1 ? clarification : nil
        }
        guard candidates.count == 1, let target = candidates.first else { return clarification }

        let tap: Action = usingImage
            ? .tapPoint(x: target.centerX, y: target.centerY)
            : .tap(element: target.index)
        let done = Action.done(summary: "Tapped \(target.label)")
        if usingImage, let risk = RiskGate.risk(of: tap, in: observation) {
            return [.confirm(what: risk), tap, done]
        }
        return [tap, done]
    }

    private static let clarification: [Action] = [
        .say(text: "Which one should I tap?"),
        .done(summary: "Which one should I tap?"),
    ]

    private enum Direction: String {
        case left, right, top, bottom

        func contains(_ element: ScreenElement, on observation: Observation) -> Bool {
            switch self {
            case .left: element.centerX < observation.width / 2
            case .right: element.centerX > observation.width / 2
            case .top: element.centerY < observation.height / 2
            case .bottom: element.centerY > observation.height / 2
            }
        }
    }
}
