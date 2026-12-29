#if os(iOS) || os(macOS)
import Foundation
import ImageIO
import Vision
#endif

extension ScreenElement {
    /// A keyboard or keypad key. Tapping one enters a character and leaves the layout alone.
    var isKey: Bool { kind == "Key" }

    /// A field that takes the keyboard when tapped.
    var isTextInput: Bool { ["TextField", "SecureTextField", "SearchField", "TextView"].contains(kind) }

    /// An on/off control. Tapping one changes a setting; it never sends or deletes.
    var isToggle: Bool { kind == "Switch" || kind == "Toggle" }

    func contains(x pointX: Double, y pointY: Double) -> Bool {
        pointX >= x && pointX <= x + width && pointY >= y && pointY <= y + height
    }
}

extension Observation {
    /// Every listed element whose frame contains the point, smallest first.
    func elements(atX x: Double, y: Double) -> [ScreenElement] {
        elements
            .filter { $0.contains(x: x, y: y) }
            .sorted { $0.width * $0.height < $1.width * $1.height }
    }

    /// The smallest listed element whose frame contains the point: the control a tap there
    /// most plausibly lands on. Nil when no listed element covers the point.
    func element(atX x: Double, y: Double) -> ScreenElement? {
        elements(atX: x, y: y).first
    }

    /// The element a tap acts on; nil for other actions and for taps that hit nothing listed.
    func target(of action: Action) -> ScreenElement? {
        switch action {
        case .tap(let index): element(index)
        case .tapPoint(let x, let y): element(atX: x, y: y)
        default: nil
        }
    }

    /// Where a tap touches the screen: the centre of a listed element, or the point given. Nil
    /// for other actions and for an element number that is not listed.
    func point(of action: Action) -> (x: Double, y: Double)? {
        switch action {
        case .tap(let index): element(index).map { ($0.centerX, $0.centerY) }
        case .tapPoint(let x, let y): (x, y)
        default: nil
        }
    }

    /// Whether a point is a key of the keypad or keyboard on screen, including a key the
    /// element list left out (Calculator's "=" is one).
    ///
    /// The keypad is the box around every listed key. A point inside it is a key unless it
    /// lands on a listed control that sits inside the keypad and is not a key, such as the
    /// keyboard's Return button. A larger element that merely contains the keypad is a backdrop
    /// and does not count.
    func isOnKeypad(x: Double, y: Double) -> Bool {
        let keys = elements.filter(\.isKey)
        guard let first = keys.first else { return false }
        var left = first.x, top = first.y, right = first.x + first.width, bottom = first.y + first.height
        for key in keys.dropFirst() {
            left = min(left, key.x)
            top = min(top, key.y)
            right = max(right, key.x + key.width)
            bottom = max(bottom, key.y + key.height)
        }
        guard x >= left, x <= right, y >= top, y <= bottom else { return false }
        guard let hit = element(atX: x, y: y), !hit.isKey else { return true }
        let hitIsInsideKeypad = hit.x >= left && hit.y >= top && hit.x + hit.width <= right && hit.y + hit.height <= bottom
        return !hitIsInsideKeypad
    }

    /// Why `action` cannot be performed on this screen, or nil when it can be attempted.
    func problem(with action: Action) -> String? {
        switch action {
        case .tap(let index) where element(index) == nil:
            "there is no element \(index) on the screen"
        case .tapPoint(let x, let y) where x < 0 || y < 0 || x > width || y > height:
            "the point is off the screen"
        default:
            nil
        }
    }
}

#if os(iOS) || os(macOS)
enum ScreenTextReading {
    static func elements(in jpeg: Data, width: Double, height: Double) -> [ScreenElement] {
        guard let source = CGImageSourceCreateWithData(jpeg as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return [] }
        return elements(in: image, width: width, height: height)
    }

    static func elements(in cgImage: CGImage, width logicalWidth: Double, height logicalHeight: Double) -> [ScreenElement] {
        guard logicalWidth > 0, logicalHeight > 0 else {
            return []
        }

        var rawItems: [(label: String, x: Double, y: Double, width: Double, height: Double)] = []
        let request = VNRecognizeTextRequest { req, _ in
            guard let observations = req.results as? [VNRecognizedTextObservation] else { return }
            for item in observations {
                guard let candidate = item.topCandidates(1).first else { continue }
                let text = candidate.string.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !text.isEmpty else { continue }
                let box = item.boundingBox
                let x = max(0, box.origin.x * logicalWidth)
                let y = max(0, (1.0 - box.origin.y - box.size.height) * logicalHeight)
                let width = max(1, box.size.width * logicalWidth)
                let height = max(1, box.size.height * logicalHeight)
                rawItems.append((text, x, y, width, height))
            }
        }
        request.recognitionLevel = .fast
        request.usesLanguageCorrection = false

        let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
        try? handler.perform([request])

        rawItems.sort { lhs, rhs in
            if abs(lhs.y - rhs.y) > 12 {
                return lhs.y < rhs.y
            }
            return lhs.x < rhs.x
        }

        return rawItems.enumerated().map { offset, item in
            ScreenElement(
                index: offset + 1,
                kind: "Text",
                label: item.label,
                identifier: "",
                x: item.x,
                y: item.y,
                width: item.width,
                height: item.height
            )
        }
    }
}
#endif
