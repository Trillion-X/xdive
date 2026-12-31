import AppKit
import XdiveCore

/// Ask only over ink or a sticker. A drag that began in the app below belongs to that app.
@MainActor final class UnderPointer {
    var controlBeneath: (CGPoint) async -> CGRect? = { point in
        let screens = await CursorDesk.screensNow()
        return await Task.detached(priority: .userInitiated) {
            CursorDesk.now(screens: screens, asking: [point]).controls.first
        }.value
    }
    private var answer: (at: CGPoint, control: CGRect?)?
    private(set) var isAsking = false
    private var generation = 0

    func leave() {
        answer = nil
        generation &+= 1
    }

    func mayTake(at point: CGPoint, pressed: Bool, taking: Bool, update: @escaping () -> Void) -> Bool {
        if pressed { return taking }
        if answer?.control?.contains(point) == true { return false }
        if let answer, hypot(point.x - answer.at.x, point.y - answer.at.y) <= 4 {
            return answer.control == nil
        }
        if !isAsking {
            isAsking = true
            Task { [weak self, generation] in
                guard let self else { return }
                let control = await controlBeneath(point)
                isAsking = false
                if generation == self.generation { answer = (point, control) }
                update()
            }
        }
        return false
    }
}

@MainActor final class InkPress {
    let under = UnderPointer()
    var openAt: CGPoint?
    var turn: (String, Double, Double) -> Void = { _, _, _ in }
    private var turning = Set<NSEvent.EventType>()
    private var size = 1.0
    private var angle = 0.0
    var takes = false
    var send: (String, CGPoint, Double) -> Void = { _, _, _ in }
    var release: () -> Void = {}
    var lift: (CGPoint) -> Void = { _ in }
    var post: (CGEvent) -> Void = { $0.post(tap: .cghidEventTap) }
    private var down: CGEvent?
    private var pulling = false
    private var cancelled = false
    private var passingUntil = -Double.infinity
    var busy: Bool { down != nil || !turning.isEmpty }
    var isHolding: Bool { (pulling && !cancelled) || !turning.isEmpty }
    var passing: Bool { ProcessInfo.processInfo.systemUptime < passingUntil }

    /// The two gestures may overlap. Only the last finger to leave puts it down.
    func gesture(_ event: NSEvent, editing: Bool) -> Bool {
        guard event.type == .magnify || event.type == .rotate,
              !turning.isEmpty || (editing ? openAt != nil : takes), down == nil else { return false }
        if InjectedInput.isOurs(event.cgEvent) { return true }
        if turning.isEmpty {
            size = 1
            angle = 0
            turn("start", size, angle)
        }
        turning.insert(event.type)
        if event.type == .magnify { size *= max(0.01, 1 + Double(event.magnification)) }
        else { angle -= Double(event.rotation) }
        turn("change", size, angle)
        if !event.phase.intersection([.ended, .cancelled]).isEmpty {
            turning.remove(event.type)
            if turning.isEmpty {
                turn("end", size, angle)
                if let point = event.cgEvent?.location { lift(point) }
            }
        }
        return true
    }

    func cancel() {
        cancelled = down != nil
        turning.removeAll()
        takes = false
        openAt = nil
    }

    func reset() {
        turning.removeAll()
        down = nil
        pulling = false
        cancelled = false
        takes = false
        openAt = nil
        under.leave()
    }

    /// Send the original events, including click count, keys and scroll phase. Our own questions ignore the tag.
    private func pass(_ events: [CGEvent]) {
        takes = false
        passingUntil = ProcessInfo.processInfo.systemUptime + 0.06
        release()
        for event in events {
            event.setIntegerValueField(.eventSourceUserData, value: Xdive.eventTag)
            post(event)
        }
    }

    func receive(_ event: CGEvent) -> Bool {
        guard takes || busy else { return false }
        if InjectedInput.isOurs(event) { return true }
        let point = event.location, time = Double(event.timestamp) / 1_000_000
        switch event.type {
        case .scrollWheel, .rightMouseDown, .otherMouseDown:
            pass([event])
        case .leftMouseDown:
            guard let openAt, hypot(openAt.x - point.x, openAt.y - point.y) <= 1 else {
                pass([event])
                return true
            }
            down = event.copy()
            pulling = false
            cancelled = false
        case .leftMouseDragged, .leftMouseUp:
            guard let first = down else { return false }
            let end = event.type == .leftMouseUp
            if !cancelled && !pulling && hypot(first.location.x - point.x, first.location.y - point.y) >= 4 {
                pulling = true
                send("down", first.location, Double(first.timestamp) / 1_000_000)
            }
            if pulling && !cancelled { send(end ? "up" : "move", point, time) }
            else if end && !cancelled { pass([first, event]) }
            if end {
                down = nil
                if pulling || cancelled { lift(point) }
                pulling = false
                cancelled = false
            }
        default: return false
        }
        return true
    }
}
