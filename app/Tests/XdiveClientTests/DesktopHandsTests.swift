import AppKit
import CoreGraphics
import Foundation
import Testing
import XdiveCore
@testable import XdiveClient

extension Executor {
    /// No program has this number. What is sent to it only stands in the recorder.
    static let madeUpApp: pid_t = 999_903

    /// The Finder runs on every Mac, but macOS can lose its list of what runs (second Mac, Dec 25 2026).
    func aimAtAMadeUpApp() {
        targetApp = "Made-up Mail"
        copiesOf = { $0 == "Made-up Mail" ? [Self.madeUpApp] : [] }
    }
}

/// An AI's hands on its own desktop, while the person may use the same app.
@Suite struct DesktopHandsTests {
    @Test func rowSelectionRequiresReadbackAndNeverRepeatsTheWrite() {
        var writes = 0, reads = 0
        func write() -> Bool { writes += 1; return true }
        #expect(!Executor.selectRow(set: { false }, selected: { true }))
        #expect(!Executor.selectRow(set: write, selected: { false }))
        #expect(Executor.selectRow(set: write, selected: { reads += 1; return reads == 2 }))
        #expect(writes == 2 && reads == 2)
    }

    private let mail = PlacedWindow(windowID: 2, pid: 999_902, appName: "Mail", title: "", frame: CGRect(x: -1280, y: 1149, width: 1280, height: 768))
    private let mapping = Mapping(shotW: 1280, shotH: 800, display: DisplayGeometry(id: 7, x: -1280, y: 1117, widthPt: 1280, heightPt: 800, scale: 1))

    private final class Log: @unchecked Sendable { var said: [String] = [] }

    private func hands(front: pid_t, pause: Double) -> (Executor, RecordingPoster, Log) {
        let poster = RecordingPoster(), log = Log()
        let executor = Executor(mode: .background, poster: poster)
        let window = mail
        executor.preferAX = false
        executor.appKeys = AppKeys()  // tests run side by side
        executor.desktop = { [window] }
        executor.frontmostPID = { front }
        executor.personPause = { pause }
        executor.cursorsWindow = { _ in ("", window.frame, 1) }
        executor.borrowKeys = { _ in
            log.said.append("take")
            return .borrowed { log.said.append("back after \(poster.log.count)") }
        }
        return (executor, poster, log)
    }

    private let nameFirst = "Choose the app with xdive_set_target or name a control from xdive_elements before sending input."

    @Test(arguments: [false, true]) func noInputUsesThePersonsWindow(evenIfItKeepsPasswords: Bool) {
        let (executor, poster, _) = hands(front: 1, pause: 9)
        executor.desktop = nil
        executor.isClosed = { _ in evenIfItKeepsPasswords }
        executor.hasWindow = { _ in true }
        let commands: [Command] = [
            .type(text: "hello"), .press(keys: ["a"]), .press(keys: ["cmd", "s"]),
            .scroll(x: 600, y: 400, dx: 0, dy: 1), .click(x: 600, y: 400, button: .left, count: 1),
            .click(x: 600, y: 400, button: .right, count: 1), .double(x: 600, y: 400),
            .drag(x1: 600, y1: 400, x2: 650, y2: 410), .hold(key: "shift"), .holdMouse(button: .left)
        ]
        for command in commands {
            let out = executor.inItsWindow(command, mapping: mapping) { executor.execute(command, mapping: mapping) }
            #expect(!out.ok && out.error == nameFirst, "\(command)")
            #expect(poster.log.isEmpty && executor.held.isEmpty)
        }
    }

    @Test func onlyTakeOverSendsUnnamedKeysToTheFront() {
        let poster = RecordingPoster(), executor = Executor(mode: .drive, poster: poster)
        executor.frontmostPID = { 999_901 }
        executor.whoHasTheKeys = { 999_901 }
        executor.roomLies = { _ in false }
        #expect(executor.execute(.type(text: "hello"), mapping: mapping).ok)
        #expect(!poster.log.isEmpty && poster.log.allSatisfy { $0.1 == .system })
        poster.clear()
        executor.isClosed = { $0 == 999_901 }
        #expect(executor.execute(.press(keys: ["a"]), mapping: mapping).error == Executor.keepsPasswords)
        #expect(poster.log.isEmpty)
    }

    @Test func failedInputDoesNotChooseAWindow() {
        let (executor, poster, _) = hands(front: 1, pause: 9)
        executor.desktop = nil
        executor.aimAtAMadeUpApp()
        executor.hasWindow = { _ in false }
        #expect(executor.execute(.type(text: "first"), mapping: mapping).error == Executor.noWindow)
        executor.targetApp = nil
        #expect(executor.execute(.press(keys: ["a"]), mapping: mapping).error == nameFirst)
        #expect(poster.log.isEmpty)
    }

    @MainActor @Test func choosingAnAppOnlyLetsThatChatSendInput() throws {
        var config = SessionConfig()
        config.captureEnabled = false
        let poster = RecordingPoster(), session = ClientSession(config: config, overlay: nil, poster: poster)
        let executor = session.executor
        executor.preferAX = false
        executor.isClosed = { _ in false }
        executor.appKeys = AppKeys()
        executor.copiesOf = { _ in [Executor.madeUpApp] }
        let choose = #"{"target_app":"Mail","actor_session":"one"}"#
        try session.applySessionConfigure(JSONDecoder().decode(SessionConfigure.self, from: Data(choose.utf8)))
        session.work.sync {}
        func press(_ chat: String) -> ExecOutcome {
            let command = Command.press(keys: ["a"])
            return executor.inItsWindow(command, mapping: mapping, by: chat) { executor.execute(command, mapping: mapping) }
        }
        #expect(press("two").error == nameFirst && poster.log.isEmpty)
        #expect(press("one").ok && !poster.log.isEmpty)
        poster.clear()
        try session.applySessionConfigure(JSONDecoder().decode(SessionConfigure.self, from: Data(#"{"clear_target_app":true}"#.utf8)))
        session.work.sync {}
        #expect(press("one").error == nameFirst && poster.log.isEmpty)
    }

    /// A window closes while its chat works in the one app chosen for it: the next step goes on in that app.
    @Test func aClosedWindowDoesNotShutItsChatOutOfTheChosenApp() {
        let (executor, poster, _) = hands(front: 1, pause: 9)
        executor.desktop = nil
        executor.aimAtAMadeUpApp()
        executor.targetOwner = "one"
        var open: Executor.BackgroundWindow? = .init(pid: Executor.madeUpApp, wid: 78, bounds: its.bounds)
        executor.hasWindow = { _ in true }
        executor.windowWithKeys = { _ in open }
        executor.windowByID = { _, wid in open.flatMap { $0.wid == wid ? $0 : nil } }
        executor.identity = { ProcessIdentity(pid: $0, startSec: 1, startUsec: 0) }
        let key = Command.press(keys: ["a"])
        func press(_ chat: String) -> ExecOutcome { executor.inItsWindow(key, mapping: mapping, by: chat) { executor.execute(key, mapping: mapping) } }
        #expect(press("one").ok)
        open = .init(pid: Executor.madeUpApp, wid: 79, bounds: its.bounds)
        poster.clear()
        #expect(press("one").ok && !poster.log.isEmpty)
        poster.clear()
        #expect(press("two").error == nameFirst && poster.log.isEmpty)
    }

    /// An AI chooses an app while the step of another one still runs: the app's own thread goes on.
    @MainActor @Test func choosingAnAppNeverWaitsForAStepThatRuns() throws {
        var config = SessionConfig()
        config.captureEnabled = false
        let session = ClientSession(config: config, overlay: nil, poster: RecordingPoster()), step = DispatchSemaphore(value: 0)
        session.work.async { _ = step.wait(timeout: .now() + 3) }
        let began = Date()
        try session.applySessionConfigure(JSONDecoder().decode(SessionConfigure.self, from: Data(#"{"target_app":"Mail","actor_session":"one"}"#.utf8)))
        #expect(Date().timeIntervalSince(began) < 1.5)
        step.signal()
        session.work.sync {}
        #expect(session.executor.targetApp == "Mail" && session.executor.targetOwner == "one")
    }

    @Test func onlyTheSameChatCanContinueInTheNamedWindow() {
        let (executor, poster, _) = hands(front: 1, pause: 9)
        executor.desktop = nil
        let field = ElementSnapshot(role: "AXButton", name: "Next", frame: [-700, 1500, 40, 20], enabled: true, pid: its.pid)
        let node = AXNode.application(pid: its.pid)
        var current: Executor.BackgroundWindow? = its
        executor.lookAt = { _ in field }
        executor.windowOf = { [its] _ in (its, false) }
        executor.press = { _ in .success }
        executor.windowWithKeys = { _ in current }
        executor.windowByID = { [its] _, _ in its }
        executor.identity = { ProcessIdentity(pid: $0, startSec: 1, startUsec: 0) }
        executor.hasWindow = { _ in true }
        func act(_ cmd: Command, by: String = "one") -> ExecOutcome {
            executor.inItsWindow(cmd, at: cmd.element == nil ? nil : node, mapping: mapping, by: by) {
                if cmd.element != nil { return executor.executeElement(cmd, node: node, expected: field, mapping: mapping) }
                return executor.execute(cmd, mapping: mapping)
            }
        }
        #expect(act(.pressElement(n: 1)).ok)
        executor.frontmostPID = { 999_901 }
        executor.isClosed = { $0 == 999_901 }
        #expect(act(.type(text: "hello")).ok)
        #expect(act(.press(keys: ["cmd", "s"])).ok)
        #expect(act(.scroll(x: 600, y: 400, dx: 0, dy: 1)).ok)
        #expect(act(.click(x: 600, y: 400, button: .left, count: 1)).ok)
        #expect(!poster.log.isEmpty && poster.log.allSatisfy { $0.1 == .window(its.wid, of: its.pid, at: its.bounds) })
        poster.clear()
        #expect(act(.press(keys: ["a"]), by: "two").error == nameFirst)
        current = .init(pid: its.pid, wid: 79, bounds: its.bounds)
        #expect(!act(.press(keys: ["cmd", "n"])).ok)
        #expect(!act(.type(text: "elsewhere")).ok)
        current = its
        executor.windowByID = { _, _ in nil }
        #expect(!act(.click(x: 600, y: 400, button: .left, count: 1)).ok)
        #expect(!act(.type(text: "closed")).ok && poster.log.isEmpty)
    }

    @MainActor @Test func twoLinesInOneCallStayWithTheControlEvenWhenTheFrontChanges() async throws {
        var config = SessionConfig()
        (config.mode, config.captureEnabled, config.flyToTargets) = (.background, false, false)
        let poster = RecordingPoster(), session = ClientSession(config: config, overlay: nil, poster: poster)
        session.latest = mapping
        let executor = session.executor
        executor.preferAX = false
        executor.appKeys = AppKeys()
        executor.isClosed = { $0 == 999_901 }
        executor.frontmostPID = { 999_902 }
        executor.hasWindow = { _ in true }
        executor.windowWithKeys = { [its] _ in its }
        executor.windowByID = { [its] _, _ in its }
        executor.identity = { ProcessIdentity(pid: $0, startSec: 1, startUsec: 0) }
        executor.windowOf = { [its] _ in (its, false) }
        let field = ElementSnapshot(role: "AXTextField", name: "Search", frame: [-700, 1500, 40, 20], enabled: true, pid: its.pid)
        executor.lookAt = { _ in field }
        var info = AXElementInfo(role: field.role, title: field.name, x: 580, y: 383, w: 40, h: 20)
        info.n = 1
        let table = session.tables.add([ElementEntry(info: info, actionable: true, snapshot: field, ref: AXNode.application(pid: its.pid))])
        var scroll = WireCommand(cmdID: "s", line: "scroll 600 393 0 500", mode: "background")
        scroll.window_element = .init(table: table, n: 1)
        scroll.by = "one"
        var type = WireCommand(cmdID: "t", line: #"type "hello""#, mode: "background")
        type.by = "one"
        var other = type
        (other.cmd_id, other.by) = ("o", "two")
        var results: [ExecOutcome] = []
        session.events.commandDone = { _, out in
            results.append(out)
            executor.frontmostPID = { 999_901 }
        }
        session.queue = [scroll, type, other]
        session.pump()
        let end = Date().addingTimeInterval(20)
        while results.count < 3 && Date() < end { try await Task.sleep(for: .milliseconds(5)) }
        #expect(results.map(\.ok) == [true, true, false] && results.last?.error == nameFirst)
        #expect(poster.log.contains { $0.0.kind == .scroll } && poster.log.contains { $0.0.kind == .unicode })
        #expect(poster.log.allSatisfy { $0.1 == .window(its.wid, of: its.pid, at: its.bounds) })
    }

    @Test func itTakesTheKeysForItsWindowAndGivesThemBackAfterItActed() {
        let (executor, poster, log) = hands(front: 1, pause: 0)
        #expect(executor.execute(.type(text: "hi"), mapping: mapping).ok)
        #expect(poster.log.allSatisfy { $0.1 == .process(mail.pid) } && !poster.log.isEmpty)
        #expect(log.said == ["take", "back after \(poster.log.count)"], "the person is in another app, so nothing waits")
    }

    /// Seen in the real app: the words were gone, and the AI heard "ok".
    @Test func anAppWithoutAWindowIsNotTypedInButStillHearsAShortcut() {
        let (executor, poster, _) = hands(front: 1, pause: 9)
        executor.desktop = nil
        executor.aimAtAMadeUpApp()
        executor.hasWindow = { _ in false }
        let out = executor.execute(.type(text: "hi"), mapping: mapping)
        #expect(!out.ok && out.error == Executor.noWindow && poster.log.isEmpty)
        #expect(executor.execute(.press(keys: ["cmd", "n"]), mapping: mapping).ok && !poster.log.isEmpty, "that is how it gets a window")
        executor.hasWindow = { _ in true }
        #expect(executor.execute(.type(text: "hi"), mapping: mapping).ok)
    }

    /// The person stepped back to look at everybody: a real click would land on what they look at.
    @Test func aRealClickWaitsUntilThePersonIsHomeAgain() {
        let screen = DisplayGeometry(id: 1, x: 0, y: 0, widthPt: 1000, heightPt: 800, scale: 1), left = CGRect(x: 0, y: 0, width: 500, height: 800)
        func click(_ x: Int, homeAfter looks: Int) -> (ExecOutcome, Int) {
            let poster = RecordingPoster(), executor = Executor(mode: .drive, poster: poster)
            var looked = 0
            executor.stepsBackFor = 0.3
            executor.roomLies = { points in
                looked += 1
                return looked <= looks && (points.isEmpty || points.contains(where: left.contains))
            }
            return (executor.execute(.click(x: x, y: 100, button: .left, count: 1), mapping: Mapping(shotW: 1000, shotH: 800, display: screen)), poster.log.count)
        }
        let (waited, posted) = click(100, homeAfter: 2)
        #expect(waited.ok && posted > 0, "it comes a moment later")
        let (refused, none) = click(100, homeAfter: .max)
        #expect(!refused.ok && refused.error == Executor.personSteppedBack && none == 0)
        #expect(click(900, homeAfter: .max).0.ok, "their other screen is as it was")
    }

    @Test func whileThePersonTypesInTheSameAppNothingIsDone() {
        let (executor, poster, log) = hands(front: mail.pid, pause: 0.2)
        let out = executor.execute(.type(text: "hi"), mapping: mapping)
        #expect(!out.ok && out.error == Executor.personIsThere)
        #expect(poster.log.isEmpty && log.said.isEmpty)
    }

    @Test func onceThePersonPausesItGoesOn() {
        let (executor, poster, log) = hands(front: mail.pid, pause: 5)
        #expect(executor.execute(.type(text: "hi"), mapping: mapping).ok)
        #expect(!poster.log.isEmpty && log.said.count == 2)
    }

    /// Three AIs in one app for half an hour: words of one landed at another, because each took the keys while another still typed.
    @Test func twoAIsInOneAppNeverActAtTheSameTime() async {
        let keys = AppKeys(), log = Log(), lock = NSLock()
        await withTaskGroup(of: Void.self) { all in
            for name in ["a", "b", "c"] {
                let (executor, _, _) = hands(front: 1, pause: 9)
                executor.appKeys = keys
                executor.borrowKeys = { _ in
                    lock.withLock { log.said.append("take \(name)") }
                    return .borrowed { lock.withLock { log.said.append("back \(name)") } }
                }
                nonisolated(unsafe) let its = executor
                all.addTask { [mapping] in for _ in 0..<3 { #expect(its.execute(.type(text: name), mapping: mapping).ok) } }
            }
        }
        #expect(log.said.count == 18)
        for turn in stride(from: 0, to: log.said.count, by: 2) {
            #expect(log.said[turn].hasPrefix("take") && log.said[turn + 1] == "back" + log.said[turn].dropFirst(4), "\(log.said)")
        }
    }

    @Test func whileThePersonIsInAPictureOfAnAppNoAIActsInIt() async throws {
        let keys = AppKeys(), poster = RecordingPoster(), (executor, _, log) = hands(front: 1, pause: 9)
        (executor.appKeys, executor.waitsForOthers) = (keys, 0.05)
        let router = SurfaceInputRouter(poster: poster, places: FakePlaces(screens: [7: CGRect(x: -1280, y: 1117, width: 1280, height: 800)], listed: [mail]), appKeys: keys) { _ in .itsAlready }
        let tile = SurfaceTile(
            id: "t", actor: ActorSeen(id: "a", name: "Nova", voice: nil, working_on: nil, speaking: false), providerID: "virtual_display", locality: "local", title: "", displayID: 7,
            feedState: ActorSurfaceFeedState(actorID: "a", providerID: "virtual_display", tierID: "live", status: .dormant), bounds: SurfaceCoordBounds(widthPt: 640, heightPt: 400)
        )
        #expect(keys.tryTake(mail.pid, for: log))
        let typing = Task { try await router.send(SurfaceInputEvent(kind: .text, text: "hello"), to: tile) }
        try await Task.sleep(for: .milliseconds(30))
        #expect(poster.log.isEmpty, "an AI is still in the middle of something")
        keys.leave(mail.pid, for: log)
        _ = try await typing.value
        #expect(!poster.log.isEmpty)
        #expect(executor.execute(.type(text: "hi"), mapping: mapping).error == Executor.personIsThere)
        router.giveKeysBack()
        #expect(executor.execute(.type(text: "hi"), mapping: mapping).ok)
    }

    @Test func whenItsDesktopIsGoneItNeverSeesThePersonsScreenInstead() {
        var config = SessionConfig()
        #expect(!ClientSession(config: config).configCapture().isOnlyThatDisplay)
        config.desktopID = "desktop:1"
        config.captureMode = .screen
        config.capture.displayID = 7
        let options = ClientSession(config: config).configCapture()
        #expect(options.isOnlyThatDisplay && options.displayID == 7)
    }

    /// The check for an expected text read the app in front of the person, and gave the AI the words it found there.
    @Test func whatAStepShouldShowIsLookedForOnItsDesktopOnly() {
        var config = SessionConfig()
        config.desktopID = "desktop:1"
        config.capture.displayID = 7
        let session = ClientSession(config: config)
        let cmd = WireCommand(cmdID: "c", line: "click 1 1", frameSeq: 1, mode: "background")
        var looked: [AXTextVerifier.Place] = []
        session.axVerifier = { _, place in
            looked.append(place)
            return AXVerificationResult(verified: false, matchedText: nil, matchedRole: nil, elapsedMs: 0, nodesChecked: 0)
        }
        func check() { session.pendingVerifications["c"] = .init(expectedText: "Sent"); _ = session.checkAfter(cmd)(ExecOutcome(ok: true, via: "ax")) }
        session.executor.desktop = { [] }
        check()
        #expect(looked.last?.app == nil && looked.last?.screen != nil, "no window there: nothing is read")
        let me = ProcessInfo.processInfo.processIdentifier
        session.executor.desktop = { [mail] in [PlacedWindow(windowID: 3, pid: me, appName: "Mine", title: "", frame: mail.frame)] }
        check()
        #expect(looked.count == 2 && looked.last?.screen != nil, "in an app the person has open too, only its windows there are read")
        session.isManager = { $0 == me }
        check()
        #expect(looked.count == 3 && looked.last?.app == nil, "an app that keeps passwords is closed here too")
        let screen = CGRect(x: -1280, y: 1117, width: 1280, height: 800)
        #expect(AXTextVerifier.isOn(screen) { mail.frame } && AXTextVerifier.isOn(nil) { nil })
        #expect(!AXTextVerifier.isOn(screen) { CGRect(x: 200, y: 200, width: 560, height: 448) } && !AXTextVerifier.isOn(screen) { nil })
        #expect(!AXTextVerifier.isOn(.null) { mail.frame }, "its screen just went away")
    }

    /// Its app would put the words into another window, maybe the person's.
    @Test func whenItsWindowJustLeftNothingIsTyped() {
        let (executor, poster, _) = hands(front: 1, pause: 9)
        executor.borrowKeys = { _ in .notThere }
        #expect(executor.execute(.type(text: "hi"), mapping: mapping).error == Executor.windowLeft)
        #expect(poster.log.isEmpty)
        #expect(executor.execute(.click(x: 10, y: 100, button: .left, count: 1), mapping: mapping).ok, "a click names its window, also a menu")
        var looks = 0
        executor.borrowKeys = { _ in
            looks += 1
            return looks < 3 ? .notThere : .itsAlready
        }
        #expect(executor.execute(.type(text: "hi"), mapping: mapping).ok, "it is found a moment later")
    }

    /// macOS puts a little window beside the cursor. It says yes when it is asked to take the keys, and never has them, so an AI's
    /// word went into another window of that app, on the person's screen (Dec 24 2026).
    @Test func aYesIsNotEnoughTheWindowMustReallyHaveTheKeys() {
        let log = Log()
        func borrow(hasThemAfter looks: Int) -> AXWindowMover.Keys {
            var looked = 0
            return AXWindowMover.borrow(isMain: { looked += 1; return looked > looks }, makeMain: { true }, unsure: .notThere) { log.said.append("back") }
        }
        guard case .notThere = borrow(hasThemAfter: .max) else { Issue.record("the helper counted as its window"); return }
        #expect(log.said == ["back"], "the window that had them keeps them")
        guard case .borrowed = borrow(hasThemAfter: 3) else { Issue.record("a slow app is asked again"); return }
        guard case .itsAlready = borrow(hasThemAfter: 0) else { Issue.record("it had them"); return }
    }

    @Test func nothingIsTypedWhileTheCursorStandsInAWindowThatIsNotOnItsDesktop() {
        let (executor, poster, log) = hands(front: 1, pause: 9)
        let elsewhere: [(title: String, frame: CGRect, id: CFHashCode)?] = [("The person's letter", CGRect(x: 200, y: 200, width: 560, height: 448), 2), nil]
        for where_ in elsewhere {
            executor.cursorsWindow = { _ in where_ }
            #expect(executor.execute(.type(text: "hi"), mapping: mapping).error == Executor.windowLeft)
            #expect(executor.execute(.press(keys: ["cmd", "a"]), mapping: mapping).error == Executor.windowLeft)
        }
        #expect(poster.log.isEmpty && log.said.filter { $0 == "take" }.count == log.said.filter { $0.hasPrefix("back") }.count)
        executor.cursorsWindow = { [mail] _ in ("A question over it", mail.frame.insetBy(dx: 300, dy: 200), 3) }
        let out = executor.execute(.type(text: "hi"), mapping: mapping)
        #expect(out.ok && out.observed["window"] == "A question over it", "a dialog of that window, and the AI hears which")
    }

    /// The person clicks into their own window of the same app while the AI's long text is on its way.
    @Test(arguments: [true, false]) func longTextStopsWhenTheCursorGoesToAnotherWindowOfTheSameApp(onADesktop: Bool) {
        let (executor, poster, log) = hands(front: 1, pause: 9)
        if !onADesktop {
            executor.desktop = nil
            executor.aimAtAMadeUpApp()
        }
        executor.hasWindow = { _ in true }
        executor.cursorsWindow = { [mail] _ in
            poster.log.filter { $0.0.kind == .unicode }.count < 3 ? ("Its page", mail.frame, 1) : ("The person's letter", CGRect(x: 200, y: 200, width: 560, height: 448), 2)
        }
        let long = String(repeating: "abcdefghij", count: 40), out = executor.execute(.type(text: long), mapping: mapping)
        #expect(!out.ok && out.error == Executor.targetChanged)
        #expect(poster.log.filter { $0.0.kind == .unicode }.count == 3 && executor.held.isEmpty)
        #expect(!onADesktop || log.said.last?.hasPrefix("back") == true)
    }

    /// Seen in the real app: the person clicked into their letter, and from then on it got everything the AI typed.
    @Test(arguments: [InputMode.background, .drive]) func withoutADesktopKeysNeverFollowThePersonIntoAnotherWindow(mode: InputMode) {
        let poster = RecordingPoster(), executor = Executor(mode: mode, poster: poster)
        if mode != .drive { executor.aimAtAMadeUpApp() }
        var windows: [(title: String, frame: CGRect, id: CFHashCode)] = [("Its page", mail.frame, 1), ("The person's letter", mail.frame, 2)], cursor = 0
        var frontmost: pid_t = mode == .drive ? 7 : 1
        (executor.preferAX, executor.appKeys, executor.frontmostPID) = (false, AppKeys(), { frontmost })
        executor.whoHasTheKeys = { frontmost }
        executor.hasWindow = { _ in true }
        (executor.windowsOf, executor.cursorsWindow) = ({ _ in windows }, { _ in windows[cursor] })
        (executor.personPause, executor.personClick) = ({ 9 }, { 9 })
        func act(_ command: Command, then: () -> Void = {}) -> String? {
            executor.inItsWindow(command, mapping: mapping) { defer { then() }; return executor.execute(command, mapping: mapping) }.error
        }
        // Its very first words are broken off by the click.
        executor.cursorsWindow = { _ in windows[poster.log.contains { $0.0.kind == .unicode } ? 1 : 0] }
        #expect(act(.type(text: String(repeating: "abcdefghij", count: 40))) == Executor.targetChanged)
        cursor = 1
        executor.cursorsWindow = { _ in windows[cursor] }
        #expect(act(.press(keys: ["cmd", "a"])) == Executor.cursorElsewhere("The person's letter", "Its page"))
        cursor = 0
        #expect(act(.type(text: "one")) == nil)
        cursor = 1
        let sent = poster.log.count, why = Executor.cursorElsewhere("The person's letter", "Its page")
        #expect(act(.type(text: "two")) == why && act(.press(keys: ["cmd", "a"])) == why && poster.log.count == sent)
        _ = executor.inItsWindow(.pressElement(n: 1), mapping: mapping) { ExecOutcome(ok: true, via: "ax-press") }
        #expect(act(.type(text: "two")) == why, "a button pressed by name doesn't make the person's window its own")
        let spot = Command.click(x: Int(mail.frame.midX) + 1280, y: Int(mail.frame.midY) - 1117, button: .left, count: 1)
        _ = executor.inItsWindow(spot, mapping: mapping) { ExecOutcome(ok: true, via: "pid-events") }
        #expect(act(.type(text: "two")) == nil, "it clicked there itself")
        cursor = 0
        #expect(act(.type(text: "three")) == Executor.cursorElsewhere("Its page", "The person's letter"))
        _ = executor.inItsWindow(spot, mapping: mapping) { ExecOutcome(ok: true, via: "pid-events") }
        #expect(act(.press(keys: ["cmd", "`"])) { cursor = 1 } == nil)
        #expect(act(.type(text: "four")) == nil, "it went there itself")
        #expect(act(.press(keys: ["cmd", "n"])) == nil)
        windows.append(("New", mail.frame, 3)); cursor = 2
        #expect(act(.type(text: "five")) == nil, "a new window may come a moment later")
        windows.append(("The person's new one", mail.frame, 4)); cursor = 3
        #expect(act(.type(text: "six")) == Executor.cursorElsewhere("The person's new one", "New"), "typing opens no window")
        windows.removeLast(2); cursor = 1
        #expect(act(.press(keys: ["cmd", "a"])) == Executor.windowClosed("The person's letter", "New"))
        #expect(act(.press(keys: ["cmd", "n"])) == nil, "a new window harms nothing")
        windows.append(("Another", mail.frame, 5)); cursor = 2
        #expect(act(.type(text: "six")) == nil, "it came a moment later")
        #expect(act(.press(keys: ["cmd", "w"])) { windows.removeLast(); cursor = 0 } == nil)
        #expect(act(.type(text: "six")) == nil, "it closed that one itself")
        // Seen in the real app: it closed in the very moment after a word went in.
        windows.append(("Another", mail.frame, 6))
        #expect(act(.press(keys: ["cmd", "n"])) { cursor = 2 } == nil)
        #expect(act(.type(text: "seven")) { windows.removeLast(); cursor = 1 } == nil)
        #expect(act(.type(text: "seven")) == Executor.windowClosed("The person's letter", "Another"))
        cursor = 0
        _ = executor.inItsWindow(spot, mapping: mapping) { ExecOutcome(ok: true, via: "pid-events") }
        guard mode == .background else { return }
        // The person clicks into theirs in the very moment the AI presses something.
        #expect(act(.press(keys: ["down"])) { cursor = 1; frontmost = Executor.madeUpApp
            executor.personPause = { 0 } } == nil)
        #expect(act(.type(text: "seven")) == why)
    }

    /// "Send" in the browser Dia, whose window the test puts on another desktop. `said`: what the app answers to the press by name.
    private func presses(_ said: AXError?, in mode: InputMode = .background, window: (window: Executor.BackgroundWindow, isInView: Bool)?) -> (ExecOutcome, Executor, RecordingPoster) {
        let poster = RecordingPoster(), executor = Executor(mode: mode, poster: poster)
        let send = ElementSnapshot(role: "AXButton", name: "Send", frame: [-700, 1500, 40, 20], enabled: true, pid: Executor.madeUpApp)
        (executor.preferAX, executor.appKeys) = (false, AppKeys())
        (executor.lookAt, executor.press, executor.windowOf, executor.appName) = ({ _ in send }, { _ in said }, { _ in window }, { _ in "Dia" })
        return (executor.executeElement(.pressElement(n: 1), node: .application(pid: Executor.madeUpApp), expected: send, mapping: mapping), executor, poster)
    }
    private let its = Executor.BackgroundWindow(pid: Executor.madeUpApp, wid: 78, bounds: CGRect(x: -1280, y: 1117, width: 1280, height: 800))

    /// Seen on Dec 26 2026: the person swiped to another app, and "Send" was refused because that one lay at its place.
    @Test func aClickOnANamedThingGoesToItsOwnWindowOnWhicheverDesktop() {
        for isInView in [false, true] {
            let (out, executor, poster) = presses(.actionUnsupported, window: (its, isInView))
            #expect(out.ok && out.via == "pid-events" && out.axError == .actionUnsupported)
            #expect(poster.log.map(\.0.kind) == [.mouseMove, .mouseDown, .mouseUp])
            #expect(poster.log.allSatisfy { $0.1 == .window(78, of: its.pid, at: its.bounds) && $0.0.x == -679.5 && $0.0.y == 1510.5 })
            #expect(out.observed["away"] == (isInView ? nil : "true") && out.observed["app"] == (isInView ? nil : "Dia"))
            // The next click by its place is looked up again.
            let sent = poster.log.count
            (executor.targetApp, executor.copiesOf) = ("Another", { _ in [999_904] })
            #expect(executor.execute(.click(x: 600, y: 400, button: .left, count: 1), mapping: mapping).ok)
            #expect(poster.log.count > sent && poster.log.dropFirst(sent).allSatisfy { $0.1 == .process(999_904) })
        }
        let (out, _, poster) = presses(.success, window: (its, false))
        #expect(out.ok && out.via == "ax-press" && out.observed["away"] == "true" && poster.log.isEmpty)
    }

    @Test func aPressThatMayHaveHappenedOrHasNoWindowIsNotClicked() {
        let elsewhere = Executor.BackgroundWindow(pid: its.pid, wid: 78, bounds: CGRect(x: 0, y: 0, width: 500, height: 500))
        for (said, mode, window, why) in [
            (AXError.cannotComplete, InputMode.background, (its, false), "press_unsure"),
            (.actionUnsupported, .background, nil, "window_unknown"),
            (.actionUnsupported, .background, (elsewhere, true), "window_unknown"),
            // The real pointer presses what lies in front, and that is never this app's.
            (.actionUnsupported, .drive, (its, true), "covered"),
        ] as [(AXError, InputMode, (window: Executor.BackgroundWindow, isInView: Bool)?, String)] {
            let (out, _, poster) = presses(said, in: mode, window: window)
            #expect(!out.ok && out.error == why && poster.log.isEmpty && out.observed["away"] == nil)
        }
    }

    @Test func aWindowIsKnownByItsNumberOrByAFrameNoOtherOneHas() {
        func row(_ pid: pid_t, _ wid: Int, _ x: CGFloat, isInView: Bool = false) -> [String: Any] {
            [kCGWindowOwnerPID as String: pid, kCGWindowNumber as String: wid, kCGWindowBounds as String: ["X": x, "Y": 0, "Width": 100, "Height": 100] as [String: CGFloat]]
                .merging(isInView ? [kCGWindowIsOnscreen as String: true] : [:]) { $1 }
        }
        let all = [row(1, 10, 0, isInView: true), row(2, 20, 0), row(2, 21, 50, isInView: true), row(2, 22, 50)]
        func look(_ number: CGWindowID?, _ x: CGFloat) -> (window: Executor.BackgroundWindow, isInView: Bool)? {
            Executor.window(of: 2, number: number, frame: CGRect(x: x, y: 0, width: 100, height: 100), in: all)
        }
        #expect(look(21, 0)?.window.wid == 21 && look(21, 0)?.isInView == true)
        #expect(look(nil, 0)?.window.wid == 20 && look(nil, 0)?.isInView == false, "the other app's window has that frame too")
        #expect(look(nil, 50) == nil && look(nil, 70) == nil && look(10, 70) == nil)
    }

    /// It waits for its turn in the app. Meanwhile the person goes to another window of it.
    @Test func whereTheCursorIsCountsOnceItsTurnHasCome() {
        let poster = RecordingPoster(), executor = Executor(mode: .background, poster: poster), keys = AppKeys(), other = Executor(mode: .background, poster: RecordingPoster())
        let windows: [(title: String, frame: CGRect, id: CFHashCode)] = [("Its page", mail.frame, 1), ("The person's letter", mail.frame, 2)]
        executor.aimAtAMadeUpApp()
        nonisolated(unsafe) var cursor = 0
        (executor.preferAX, executor.appKeys, executor.frontmostPID, executor.waitsForOthers) = (false, keys, { 1 }, 60)
        (executor.hasWindow, executor.windowsOf, executor.cursorsWindow) = ({ _ in true }, { _ in windows }, { _ in windows[cursor] })
        (executor.personPause, executor.personClick) = ({ 9 }, { 9 })
        func types(_ text: String) -> String? { executor.inItsWindow(.type(text: text), mapping: mapping) { executor.execute(.type(text: text), mapping: mapping) }.error }
        #expect(types("one") == nil)
        let pid = executor.targetPID(at: nil)!, sent = poster.log.count
        #expect(keys.take(pid, for: other, within: 0))
        Thread.detachNewThread {  // the shared queues can be busy for seconds while all tests run
            usleep(300_000)
            cursor = 1
            keys.leave(pid, for: other)
        }
        #expect(types("two") == Executor.cursorElsewhere("The person's letter", "Its page") && poster.log.count == sent)
    }

    /// Seen in the real app: xDive started in dry-run, an AI switched it to drive, heard "ok" for every press, and nothing was pressed.
    @Test func whatPostsTheKeysChangesWithTheMode() {
        let executor = Executor(mode: .dryRun)
        #expect(executor.poster is RecordingPoster)
        for (mode, isReal) in [(InputMode.background, true), (.dryRun, false), (.drive, true), (.guide, false)] {
            executor.mode = mode
            #expect(executor.poster is CGEventPoster == isReal, "\(mode)")
        }
        let poster = RecordingPoster(), given = Executor(mode: .background, poster: poster)
        given.mode = .drive
        #expect(given.poster as? RecordingPoster === poster, "one that was given stays")
    }

    @Test func aSpotWithoutAWindowIsRefusedAndNeverThePersonsScreen() {
        let (executor, poster, _) = hands(front: 1, pause: 9)
        executor.desktop = { [] }
        #expect(executor.execute(.click(x: 10, y: 10, button: .left, count: 1), mapping: mapping).error == "no_target_app")
        #expect(poster.log.isEmpty)
    }
}
