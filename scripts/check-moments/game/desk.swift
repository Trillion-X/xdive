import AppKit
import ApplicationServices
import ScreenCaptureKit

// A hand and a film for a Mac that nobody uses: it takes the pointer.
//   desk wide                    the largest screen this Mac offers, up to 1920 across
//   desk film FILE               films the screen, pointer and all, until it is interrupted
//   desk click PROGRAM WHAT      presses the thing with this name, or of this role, in a program (its number or bundle id)
setbuf(stdout, nil)
let words = Array(CommandLine.arguments.dropFirst())
func wait(_ seconds: Double) { Thread.sleep(forTimeInterval: seconds) }

func wide() {
    let display = CGMainDisplayID(), all = CGDisplayCopyAllDisplayModes(display, nil) as? [CGDisplayMode] ?? []
    print("modes: " + Set(all.map { "\($0.width)x\($0.height)" }).sorted().joined(separator: " "))
    if let best = all.filter({ $0.width <= 1920 && $0.isUsableForDesktopGUI() }).max(by: { ($0.width, $0.height) < ($1.width, $1.height) }) {
        var change: CGDisplayConfigRef?
        CGBeginDisplayConfiguration(&change)
        CGConfigureDisplayWithDisplayMode(change, display, best, nil)
        print("set: \(CGCompleteDisplayConfiguration(change, .forSession).rawValue)")
    }
    wait(1)
    let now = CGDisplayBounds(display)
    print("screen \(Int(now.width))x\(Int(now.height))")
}

final class Film: NSObject, SCRecordingOutputDelegate {
    func run(_ path: String) async throws {
        guard let display = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true).displays.first else { return print("no display") }
        let how = SCStreamConfiguration(), file = SCRecordingOutputConfiguration()
        (how.width, how.height, how.showsCursor) = (display.width, display.height, true)
        how.minimumFrameInterval = CMTime(value: 1, timescale: 60)
        file.outputURL = URL(fileURLWithPath: path)
        file.outputFileType = .mp4
        let stream = SCStream(filter: SCContentFilter(display: display, excludingWindows: []), configuration: how, delegate: nil)
        try stream.addRecordingOutput(SCRecordingOutput(configuration: file, delegate: self))
        try await stream.startCapture()
        print("films")
        signal(SIGINT, SIG_IGN)
        let (ends, end) = AsyncStream<Void>.makeStream()
        let source = DispatchSource.makeSignalSource(signal: SIGINT)
        source.setEventHandler { end.finish() }
        source.resume()
        for await _ in ends {}
        source.cancel()
        try await stream.stopCapture()
        try await Task.sleep(for: .milliseconds(700))
    }
}

func value(_ of: AXUIElement, _ name: String) -> CFTypeRef? { var found: CFTypeRef?; AXUIElementCopyAttributeValue(of, name as CFString, &found); return found }

func thing(_ program: pid_t, _ what: String) -> CGRect? {
    let app = AXUIElementCreateApplication(program)
    AXUIElementSetMessagingTimeout(app, 3)
    var next = (value(app, "AXWindows") as? [AXUIElement] ?? []) + (value(app, "AXChildren") as? [AXUIElement] ?? []), looked = 0
    while !next.isEmpty, looked < 4000 {
        let one = next.removeFirst()
        looked += 1
        var frame = CGRect.zero
        if let box = value(one, "AXFrame"), CFGetTypeID(box) == AXValueGetTypeID() { AXValueGetValue(box as! AXValue, .cgRect, &frame) }
        let names = ["AXRole", "AXTitle", "AXDescription"].compactMap { value(one, $0) as? String }
        if frame.width > 1, names.contains(what) { return frame }
        next += value(one, "AXChildren") as? [AXUIElement] ?? []
    }
    return nil
}

func post(_ kind: CGEventType, _ at: CGPoint) {
    let event = CGEvent(mouseEventSource: nil, mouseType: kind, mouseCursorPosition: at, mouseButton: .left)
    if kind != .mouseMoved { event?.setIntegerValueField(.mouseEventClickState, value: 1) }
    event?.post(tap: .cghidEventTap)
}

func click(_ program: String, _ what: String) -> Bool {
    for _ in 0..<60 {
        let pid = pid_t(program) ?? NSRunningApplication.runningApplications(withBundleIdentifier: program).first?.processIdentifier
        if let pid, let frame = thing(pid, what) {
            wait(0.5)
            let from = CGEvent(source: nil)?.location ?? .zero, to = CGPoint(x: frame.midX, y: frame.midY)
            for step in 1...45 {
                let t = Double(step) / 45, eased = t * t * (3 - 2 * t)
                post(.mouseMoved, CGPoint(x: from.x + (to.x - from.x) * eased, y: from.y + (to.y - from.y) * eased))
                wait(1.0 / 60)
            }
            wait(0.25)
            post(.leftMouseDown, to)
            wait(0.06)
            post(.leftMouseUp, to)
            // What was posted last goes with a program that ends too soon.
            wait(0.3)
            let down = CGEventSource.buttonState(.combinedSessionState, button: .left)
            print("pressed \(what) at \(Int(to.x)),\(Int(to.y))\(down ? ", and the button is still down" : "")")
            return true
        }
        wait(0.25)
    }
    print("nothing called \(what), may read the screen: \(AXIsProcessTrusted())")
    return false
}

switch words.first {
case "wide": wide()
case "film":
    let done = DispatchSemaphore(value: 0)
    Task.detached { do { try await Film().run(words[1]) } catch { print("no film: \(error.localizedDescription)") }; done.signal() }
    done.wait()
case "click": exit(click(words[1], words[2]) ? 0 : 1)
default: print("desk wide | film FILE | click PROGRAM WHAT"); exit(2)
}
