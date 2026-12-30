import AppKit
import Combine
import ScreenLookMacChrome
import SwiftUI
import Testing
import XdiveCore
@testable import XdiveClient

/// The real session, input planner, poster boundary and SwiftUI cursor. Only the destination
/// is different: an AppKit button in an unordered window, never the computer's input stream.
@MainActor @Suite(.serialized, .motion(reduced: false))
struct PressOrderTests {
    @MainActor final class ButtonPost: NSObject, EventPoster {
        let button = NSButton()
        var ready = 0.0, arrived = 0.0, touch = 0.0, down = 0.0, reaction = 0.0, enqueued = 0.0
        var point = CGPoint.zero
        var done = false
        var contact: CursorContact?
        var deliveries = 0
        nonisolated func post(_ e: OSEvent, to target: PostTarget) {
            guard e.kind == .mouseDown else { return }
            let time = BuddyModel.now
            DispatchQueue.main.async {
                self.down = time
                self.button.sendAction(self.button.action, to: self)
            }
        }
        @objc func pressed() {
            reaction = BuddyModel.now
            deliveries += 1
            button.title = "Sent"
        }
    }

    struct Contact: View {
        @ObservedObject var place: LiveCursor.Place
        let post: ButtonPost
        var body: some View {
            Color.clear.onChange(of: place.contact.map(ObjectIdentifier.init)) { _, _ in
                guard let request = place.contact, request.point == post.point,
                      place.tip == request.point, post.touch == 0 else { return }
                post.contact = request
                post.touch = BuddyModel.now
            }
        }
    }

    @Test(.motion(reduced: true)) func guideAndHiddenInput() async throws {
        let day = try LiveCursorsTests.Day(["AI"])
        let cursors = day.cursors
        day.hear(LiveCursorsTests.Day.row("AI"))
        day.pass(1)
        let cursor = try #require(day["AI"])
        let overlay = OverlayController(model: BuddyModel(defaults: day.store), cursors: cursors)
        var displays = 0
        overlay.cursorWindow = { _ in displays += 1; return nil }
        cursors.away = LiveCursorsTests.screen.bounds
        let poster = RecordingPoster()
        var touches = [CGPoint]()
        let clicks = cursor.$clicks.dropFirst().sink { _ in touches.append(cursor.place.tip) }
        defer { withExtendedLifetime(clicks) {} }
        for mode in [InputMode.guide, .drive] {
            var cfg = SessionConfig()
            cfg.mode = mode
            cfg.driveConsent = true
            cfg.captureEnabled = false
            let s = ClientSession(config: cfg, overlay: overlay, poster: poster)
            s.executor.desktop = { [] }
            s.executor.frontmostPID = { nil }
            s.executor.whoHasTheKeys = { nil }
            s.executor.pointerLocation = { (0, 0) }
            s.executor.whoseWindow = { _ in nil }
            s.executor.roomLies = { _ in false }
            s.latest = Mapping(shotW: 1512, shotH: 982, display: FlightDispatchTests.display)
            var done = 0
            s.events.commandDone = { _, out in
                #expect(out.ok == mode.postsInput)
                done += 1
            }
            let commands = ["click 300 100", "scroll 340 100 0 30", "drag 340 100 490 300", "type \"x\"", "press a"]
            for (i, line) in commands.enumerated() {
                var cmd = WireCommand(cmdID: "c\(i)", line: line, mode: mode.rawValue)
                cmd.by = cursor.id
                s.queue = [cmd]
                s.pump()
                await FlightDispatchTests().waitUntil(2) { done > i }
                try #require(done == i + 1)
                if !mode.postsInput { #expect(cursor.clicks == 0 && poster.log.isEmpty) }
                if mode.postsInput && i == 2 { #expect(cursor.place.tip == CGPoint(x: 490.5, y: 300.5)) }
            }
        }
        #expect(displays == 0 && cursor.clicks == 2)
        #expect(touches == [CGPoint(x: 300.5, y: 100.5), CGPoint(x: 340.5, y: 100.5)])
        for kind in [OSEvent.Kind.mouseDown, .scroll, .mouseDrag, .unicode, .keyDown] {
            #expect(poster.log.contains { $0.0.kind == kind })
        }
    }

    @Test func failedPostHasNoPress() async throws {
        final class RefusingPoster: EventPoster {
            func post(_ e: OSEvent, to target: PostTarget) throws {
                if e.kind == .mouseDown { throw PostError.noPostAccess }
            }
        }
        let day = try LiveCursorsTests.Day(["AI"])
        day.hear(LiveCursorsTests.Day.row("AI"))
        day.pass(1)
        let cursor = try #require(day["AI"])
        let overlay = OverlayController(model: BuddyModel(defaults: day.store), cursors: day.cursors)
        var cfg = SessionConfig()
        cfg.mode = .drive
        cfg.driveConsent = true
        cfg.captureEnabled = false
        let session = ClientSession(config: cfg, overlay: overlay, poster: RefusingPoster())
        session.executor.desktop = { [] }
        session.executor.pointerLocation = { (0, 0) }
        session.executor.whoseWindow = { _ in nil }
        session.executor.roomLies = { _ in false }
        session.latest = Mapping(shotW: 1512, shotH: 982, display: FlightDispatchTests.display)
        var cmd = WireCommand(cmdID: "failed", line: "click 300 100", mode: "drive")
        cmd.by = cursor.id
        session.queue = [cmd]
        session.pump()
        await FlightDispatchTests().waitUntil(2) { session.inFlight == nil }
        #expect(session.inFlight == nil && cursor.clicks == 0 && cursor.says?.contains("Accessibility") == true)
        #expect(cursor.arrow?.motion == LiveCursorsTests.look.moves["refused"]?.move)
    }

    @Test func backgroundClickBeforeReturningBorrowedFocus() async throws {
        let day = try LiveCursorsTests.Day(["AI"])
        day.hear(LiveCursorsTests.Day.row("AI"))
        day.pass(1)
        let cursor = try #require(day["AI"])
        let overlay = OverlayController(model: BuddyModel(defaults: day.store), cursors: day.cursors)
        overlay.cursorWindow = { _ in nil }
        var cfg = SessionConfig()
        cfg.mode = .background
        cfg.captureEnabled = false
        let poster = RecordingPoster()
        let session = ClientSession(config: cfg, overlay: overlay, poster: poster)
        let fixture = PlacedWindow(windowID: 1, pid: .max, appName: "Fixture", title: "", frame: LiveCursorsTests.screen.bounds)
        session.executor.desktop = { [fixture] }
        session.executor.preferAX = false
        session.executor.frontmostPID = { nil }
        session.executor.borrowKeys = { _ in .itsAlready }
        session.latest = Mapping(shotW: 1512, shotH: 982, display: FlightDispatchTests.display)
        var done = false
        session.events.commandDone = { _, out in
            #expect(out.ok && out.via == "pid-events")
            done = true
        }
        var cmd = WireCommand(cmdID: "bg", line: "click 300 100", mode: "background")
        cmd.by = cursor.id
        session.queue = [cmd]
        session.pump()
        await FlightDispatchTests().waitUntil(2) { cursor.clicks > 0 || done }
        #expect(cursor.clicks == 1 && !done)
        await FlightDispatchTests().waitUntil(2) { done }
        #expect(done && poster.log.contains { $0.0.kind == .mouseDown })
    }

    @Test func tenTargetsAcrossTwoScreens() throws {
        let names = (1...10).map { "AI \($0)" }
        let day = try LiveCursorsTests.Day(names)
        let other = LiveCursorsTests.screen.bounds.offsetBy(dx: -1600, dy: -100)
        var desk = LiveCursorsTests.Day.desk(LiveCursorsTests.Day.frame, [])
        desk.screens.append(.init(bounds: other, free: other))
        day.cursors.saw(desk, now: day.now)
        day.cursors.hear(names.map { LiveCursorsTests.Day.row($0) }, now: day.now)
        day.pass(1)
        for (i, name) in names.enumerated() {
            let point = CGPoint(x: i.isMultiple(of: 2) ? -100 : 100, y: 200 + i * 50)
            let id = "chat-" + name
            #expect(day.cursors.aim(id, at: point, touching: true, now: day.now))
        }
        day.pass(0.2)
        for (i, name) in names.enumerated() {
            let cursor = try #require(day[name])
            #expect(cursor.place.tip == CGPoint(x: i.isMultiple(of: 2) ? -100 : 100, y: 200 + i * 50))
            #expect(cursor.screen == (i.isMultiple(of: 2) ? other : LiveCursorsTests.screen.bounds))
        }
        let point = CGPoint(x: 360, y: 440)
        let first = try #require(day[names[0]])
        #expect(day.cursors.aim(first.id, at: point, touching: false, now: day.now))
        day.pass(1)
        #expect(first.place.tip != point && first.clicks == 0)
        #expect(day.cursors.aim(first.id, at: point, touching: true, now: day.now))
        #expect(first.place.tip == point)
    }

    enum MissingView: CaseIterable { case listening, noScreen, otherScreen, noFrame, covered, changed, stopped, taken, lostScreen, takenAndHidden }

    @Test(arguments: MissingView.allCases)
    func aMissingCursorNeverStrandsTheNextCommand(_ reason: MissingView) async throws {
        let day = try LiveCursorsTests.Day(["AI"])
        day.hear(LiveCursorsTests.Day.row("AI"))
        if reason == .noScreen { day.cursors.away = LiveCursorsTests.screen.bounds }
        else { day.pass(1) }
        let cursor = try #require(day["AI"])
        let overlay = OverlayController(model: BuddyModel(defaults: day.store), cursors: day.cursors)
        let window = NSWindow(contentRect: LiveCursorsTests.screen.bounds, styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        overlay.cursorWindow = { _ in window }
        var config = SessionConfig()
        config.mode = .drive
        config.driveConsent = true
        config.captureEnabled = false
        let poster = RecordingPoster()
        let session = ClientSession(config: config, overlay: overlay, poster: poster)
        defer { session.halt(nack: nil) }
        session.executor.desktop = { [] }
        session.executor.pointerLocation = { (0, 0) }
        session.executor.whoseWindow = { _ in nil }
        session.executor.roomLies = { _ in false }
        var display = FlightDispatchTests.display
        if reason == .noScreen || reason == .otherScreen { display.x = 1600 }
        session.latest = Mapping(shotW: 1512, shotH: 982, display: display)
        var click = WireCommand(cmdID: "click", line: "click 300 100", mode: "drive")
        if reason == .listening { overlay.model.hears = .init(words: "Listening") }
        else { click.by = cursor.id }
        var done = [String](), success = [Bool]()
        session.events.commandDone = { cmd, out in
            if cmd.cmd_id == "click", reason == .taken || reason == .takenAndHidden { #expect(out.error == "stale_target") }
            done.append(cmd.cmd_id)
            success.append(out.ok)
        }
        if reason == .changed {
            click.frame_seq = 1
            session.history.record(seq: 1, ts: session.clock.now() - 2, changedRect: nil)
        }
        session.queue = [click, WireCommand(cmdID: "next", line: "wait 10", mode: "drive")]
        let start = BuddyModel.now
        session.pump()
        let hidden = reason == .listening || reason == .noScreen || reason == .otherScreen
        if reason == .noScreen { #expect(cursor.here && cursor.screen == nil) }
        if reason == .otherScreen {
            #expect(cursor.here && cursor.place.tip.x > 1600 && cursor.screen?.contains(cursor.place.tip) == false)
        }
        #expect(overlay.waitingForCursor.isEmpty == hidden)
        let contact = cursor.place.contact
        if reason == .covered {
            session.executor.targetApp = "Fixture"
            session.executor.restrictClicksToTarget = true
            session.executor.windowStack = { [StackedWindow(x: 0, y: 0, w: 1600, h: 1000, isTarget: false)] }
        }
        if reason == .changed { session.history.record(seq: 2, ts: session.clock.now(), changedRect: [290, 90, 20, 20]) }
        if reason == .lostScreen || reason == .takenAndHidden { overlay.cursorWindow = { _ in nil } }
        if reason == .taken || reason == .takenAndHidden { cursor.place.contact = nil }
        let shouldClick = hidden || reason == .noFrame || reason == .lostScreen
        if reason == .stopped {
            session.halt(nack: nil)
            try await Task.sleep(for: .milliseconds(1100))
            #expect(done.isEmpty)
        } else {
            // An undrawn contact may use the full one-second fallback before the queue can run the next command.
            await FlightDispatchTests().waitUntil(5) { done.count == 2 }
            #expect(done == ["click", "next"])
            #expect(success == [shouldClick, true])
            if !hidden { #expect(BuddyModel.now - start >= 0.95) }
        }
        contact?.seen = true
        contact?.afterLayout?()
        #expect(overlay.waitingForCursor.isEmpty)
        session.work.sync {
            #expect(poster.log.filter { $0.0.kind == .mouseDown }.count == (shouldClick ? 1 : 0))
        }
    }

    /// A busy main thread can leave the view a frame behind the model. Deliberately
    /// withhold the view for longer than the entire timing budget, then mount it.
    @Test func delayedViewOwnsThePress() async throws {
        let day = try LiveCursorsTests.Day(["AI"])
        day.hear(LiveCursorsTests.Day.row("AI"))
        day.pass(1)
        let cursor = try #require(day["AI"])
        let overlay = OverlayController(model: BuddyModel(defaults: day.store), cursors: day.cursors)
        let bounds = LiveCursorsTests.screen.bounds
        let window = NSWindow(contentRect: bounds, styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        overlay.cursorWindow = { _ in window }
        var cfg = SessionConfig()
        cfg.mode = .drive
        cfg.driveConsent = true
        cfg.captureEnabled = false
        let poster = RecordingPoster()
        let session = ClientSession(config: cfg, overlay: overlay, poster: poster)
        session.executor.desktop = { [] }
        session.executor.pointerLocation = { (0, 0) }
        session.executor.whoseWindow = { _ in nil }
        session.executor.roomLies = { _ in false }
        session.latest = Mapping(shotW: 1512, shotH: 982, display: FlightDispatchTests.display)
        for i in 1...3 {
            window.contentView = NSView(frame: bounds)
            var cmd = WireCommand(cmdID: "delay-\(i)", line: "click 300 100", mode: "drive")
            cmd.by = cursor.id
            session.queue = [cmd]
            session.pump()
            try await Task.sleep(for: .milliseconds(120))
            session.work.sync { #expect(poster.log.filter { $0.0.kind == .mouseDown }.count == i - 1) }
            #expect(cursor.clicks == i - 1)
            if i == 3 { session.halt(nack: nil) }
            let view = NSHostingView(rootView: LiveCursorsView(cursors: day.cursors, talk: ActorHoverGlanceState(), screen: bounds))
            window.contentView = view
            view.layoutSubtreeIfNeeded()
            await FlightDispatchTests().waitUntil(2) { session.inFlight == nil }
            try #require(session.inFlight == nil)
            #expect(cursor.clicks == min(i, 2))
        }
        #expect(overlay.waitingForCursor.isEmpty)
        session.work.sync { #expect(poster.log.filter { $0.0.kind == .mouseDown }.count == 2) }
    }

    @Test func backgroundElementStaysOnItsOwnDesktop() async throws {
        let day = try LiveCursorsTests.Day(["AI"])
        day.hear(LiveCursorsTests.Day.row("AI"))
        day.pass(2)
        let cursor = try #require(day["AI"])
        let overlay = OverlayController(model: BuddyModel(defaults: day.store), cursors: day.cursors)
        overlay.cursorWindow = { _ in nil }
        var cfg = SessionConfig()
        cfg.mode = .background
        cfg.captureEnabled = false
        let poster = RecordingPoster()
        let session = ClientSession(config: cfg, overlay: overlay, poster: poster)
        let target = ElementSnapshot(role: "AXButton", name: "Send", frame: [280, 90, 40, 20], enabled: true, pid: 999_903)
        session.isManager = { _ in false }
        var info = AXElementInfo(role: "AXButton", title: "Send", x: 280, y: 90, w: 40, h: 20)
        info.n = 1
        let table = session.tables.add([ElementEntry(info: info, actionable: true, snapshot: target, ref: AXNode.application(pid: target.pid))])
        session.executor.lookAt = { _ in target }
        session.executor.press = { _ in .success }
        session.executor.cursorsWindow = { _ in nil }
        session.executor.windowsOf = { _ in [] }
        session.executor.appName = { _ in "Fixture" }
        session.latest = Mapping(shotW: 1512, shotH: 982, display: FlightDispatchTests.display)
        let window = Executor.BackgroundWindow(pid: target.pid, wid: 78, bounds: LiveCursorsTests.screen.bounds)
        // Also switch desktops after the preview and before the command.
        let point = CGPoint(x: 300, y: 100)
        for (i, (preview, visible)) in [(false, false), (true, false), (true, true)].enumerated() {
            let start = cursor.place.tip
            session.executor.windowOf = { _ in
                #expect(!Thread.isMainThread)
                return (window, preview)
            }
            let id = "named-\(i)"
            session.handle(FlightDispatchTests.safety(EventType.safetyStarted, [
                "cmd_id": .string(id), "by": .string(cursor.id), "element": ["table": .string(table), "n": 1]
            ]))
            await withCheckedContinuation { done in
                session.work.async { DispatchQueue.main.async { done.resume() } }
            }
            day.cursors.step(pointer: day.pointer, now: BuddyModel.now + 0.2)
            if !preview { #expect(cursor.place.tip == start && !cursor.isMoving) }
            session.executor.windowOf = { _ in
                #expect(!Thread.isMainThread)
                return (window, visible)
            }
            var cmd = WireCommand(cmdID: id, line: "press #1", mode: "background", element: .init(table: table, n: 1))
            cmd.by = cursor.id
            var result: ExecOutcome?
            session.events.commandDone = { _, out in result = out }
            session.queue = [cmd]
            session.pump()
            await FlightDispatchTests().waitUntil(2) { result != nil }
            let out = try #require(result)
            #expect(out.ok, "\(out.error ?? "")")
            #expect(out.observed["away"] == (visible ? nil : "true"))
            if !preview { #expect(cursor.place.tip == start) }
            #expect((cursor.place.tip == point) == visible)
            #expect(cursor.clicks == (visible ? 1 : 0))
        }
    }

    @Test func dispatch() async throws {
        let proof = ProcessInfo.processInfo.environment["PRESS_PROOF"].map { URL(fileURLWithPath: $0) }
        var csv = "actors,distance,trial,arrival_ms,touch_ms,down_ms,reaction_ms,pump_return_ms\n"
        var outOfOrder = [String](), late = [String]()
        var presses = 0, slowest = 0.0
        for count in [1, 10] {
            let names = (1...count).map { "AI \($0)" }
            let day = try LiveCursorsTests.Day(names)
            var look = LiveCursorsTests.look
            look.place.most = count
            let cursors = LiveCursors(settings: day.cursors.settings, look: look, see: nil)
            cursors.untouched = { 0 }
            cursors.know(names.map(LiveCursorsTests.Day.somebody), connected: [])
            cursors.saw(LiveCursorsTests.Day.desk(LiveCursorsTests.Day.frame, []), now: BuddyModel.now)
            cursors.hear(names.map { LiveCursorsTests.Day.row($0, "Ready") })
            let overlay = OverlayController(model: BuddyModel(defaults: day.store), cursors: cursors)
            let bounds = LiveCursorsTests.screen.bounds
            let window = NSWindow(contentRect: bounds, styleMask: .borderless, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            defer { window.close() }
            overlay.cursorWindow = { _ in window }
            let posts = names.map { _ in ButtonPost() }
            var config = SessionConfig()
            config.captureEnabled = false
            config.mode = .drive
            config.driveConsent = true
            let sessions = posts.map { post in
                let s = ClientSession(config: config, overlay: overlay, poster: post)
                s.executor.desktop = { [] }
                s.executor.pointerLocation = { (0, 0) }
                s.executor.whoseWindow = { _ in nil }
                s.executor.roomLies = { _ in false }
                s.frames[1] = Mapping(shotW: 1512, shotH: 982, display: FlightDispatchTests.display)
                s.latest = s.frames[1]
                s.events.commandDone = { _, _ in post.done = true }
                return s
            }
            let root = NSView(frame: bounds)
            window.appearance = NSAppearance(named: .aqua)
            root.wantsLayer = true
            root.layer?.backgroundColor = NSColor.white.cgColor
            window.contentView = root
            for (i, name) in names.enumerated() {
                cursors.act(nil, at: CGPoint(x: 400, y: 250 + i * 62), by: "chat-" + name)
            }
            let all = try names.map { name in try #require(cursors.shown.first { $0.id == "chat-" + name }) }
            let watches = zip(all, posts).map { cursor, post in
                cursor.place.$tip.sink { tip in
                    if tip == post.point, post.arrived == 0 { post.arrived = BuddyModel.now }
                }
            }
            defer { withExtendedLifetime(watches) {} }
            let live = LiveCursorsView(cursors: cursors, talk: ActorHoverGlanceState(), screen: bounds)
            let view = NSHostingView(rootView: ZStack {
                live
                ForEach(names.indices, id: \.self) { i in Contact(place: all[i].place, post: posts[i]) }
            }.frame(width: bounds.width, height: bounds.height))
            view.frame = bounds
            for post in posts {
                post.button.action = #selector(ButtonPost.pressed)
                post.button.target = post
                post.button.bezelStyle = .rounded
                root.addSubview(post.button)
            }
            root.addSubview(view)
            func frame() {
                cursors.step(pointer: day.pointer)
                root.layoutSubtreeIfNeeded()
                view.layoutSubtreeIfNeeded()
                view.displayIfNeeded()
                root.displayIfNeeded()
            }
            func picture(_ name: String) throws {
                guard let proof, count == 1 else { return }
                let region = CGRect(x: 110, y: 1000 - 390, width: 720, height: 240)
                let rep = try #require(root.bitmapImageRepForCachingDisplay(in: region))
                root.cacheDisplay(in: region, to: rep)
                try rep.representation(using: .png, properties: [:])?.write(to: proof.appendingPathComponent(name + ".png"))
            }
            frame()
            try await Task.sleep(for: .milliseconds(500))
            frame()
            for distance in [80, 1040] {
                for (i, name) in names.enumerated() {
                    cursors.act(nil, at: CGPoint(x: 250.5 + Double(distance), y: 250.5 + Double(i * 62)), by: "chat-" + name)
                }
                cursors.step(pointer: day.pointer, now: BuddyModel.now + 2)
                frame()
                let rounds = 100 / count
                for trial in 0...rounds {
                    let blocked = trial == rounds
                    for (i, post) in posts.enumerated() {
                        let x = 250 + (trial.isMultiple(of: 2) ? 0 : distance), y = 250 + i * 62
                        post.point = CGPoint(x: Double(x) + 0.5, y: Double(y) + 0.5)
                        post.button.frame = CGRect(x: x - 45, y: 1000 - y - 17, width: 90, height: 34)
                        post.button.title = "Send"
                        post.done = false
                        post.contact = nil
                        (post.arrived, post.touch, post.down, post.reaction) = (0, 0, 0, 0)
                        sessions[i].executor.targetApp = blocked ? "Fixture" : nil
                        sessions[i].executor.restrictClicksToTarget = true
                        sessions[i].executor.windowStack = { [StackedWindow(x: 0, y: 0, w: 1600, h: 1000, isTarget: false)] }
                        sessions[i].handle(FlightDispatchTests.safety(EventType.safetyStarted, [
                            "cmd_id": .string("c\(trial)"), "by": .string("chat-" + names[i]), "frame_seq": 1,
                            "target": ["x": .number(Double(x)), "y": .number(Double(y))]
                        ]))
                    }
                    frame()
                    try await Task.sleep(for: .milliseconds(8))
                    frame()
                    let clicks = all.map(\.clicks)
                    // Keep both the initial fade and the same action once the cursor is fully visible.
                    let photograph = (trial == 1 || trial == 41) && distance == 80
                    let prefix = trial == 1 ? "initial-" : ""
                    if photograph { try picture(prefix + "approach") }
                    for (i, s) in sessions.enumerated() {
                        var cmd = WireCommand(cmdID: "c\(trial)", line: "click \(Int(posts[i].point.x)) \(Int(posts[i].point.y))", frameSeq: 1, mode: "drive")
                        cmd.by = "chat-" + names[i]
                        s.queue = [cmd]
                        posts[i].ready = BuddyModel.now
                        s.pump()
                        posts[i].enqueued = BuddyModel.now
                    }
                    if photograph { try picture(prefix + "touch") }
                    let until = BuddyModel.now + 5
                    var first = true
                    repeat {
                        try await Task.sleep(for: .milliseconds(8))
                        frame()
                        if first && photograph { try picture(prefix + "reaction") }
                        first = false
                    } while posts.contains(where: { !$0.done || $0.touch == 0 }) && BuddyModel.now < until
                    frame()
                    for (i, p) in posts.enumerated() {
                        let trialName = "\(names[i]), distance \(distance), trial \(trial)"
                        try #require(p.done, "The command did not finish for \(trialName)")
                        try #require(p.arrived > 0, "The cursor did not arrive for \(trialName)")
                        try #require(p.touch > 0 && p.contact?.seen == true, "The cursor view did not acknowledge contact for \(trialName)")
                        if blocked {
                            #expect(p.down == 0 && p.reaction == 0 && all[i].clicks == clicks[i])
                            #expect(all[i].says != nil)
                        } else {
                            #expect(p.deliveries == trial + 1 && all[i].clicks == clicks[i] + 1)
                            let values = [p.arrived, p.touch, p.down, p.reaction, p.enqueued].map { String(($0 - p.ready) * 1000) }
                            let row = "\(count),\(distance),\(trial)," + values.joined(separator: ",")
                            if p.arrived > p.touch || p.touch > p.down || p.reaction < p.down { outOfOrder.append(row) }
                            (presses, slowest) = (presses + 1, max(slowest, p.down - p.touch))
                            if p.down - p.touch > 0.050 { late.append(row) }
                            csv += row + "\n"
                        }
                    }
                    if blocked {
                        try await Task.sleep(for: .milliseconds(350))
                        frame()
                        if distance == 80 { try picture("refused") }
                        for p in posts { p.deliveries = 0 }
                    }
                }
                if let proof { try csv.write(to: proof.appendingPathComponent("presses.csv"), atomically: true, encoding: .utf8) }
            }
        }
        #expect(outOfOrder.isEmpty)
        // Nobody tells a tenth of a second apart. A Mac that is slower than the one this was made on goes over 50 ms now and then.
        #expect(late.count * 10 <= presses, "\(late.count) of \(presses) presses came more than 50 ms after the touch")
        #expect(slowest < 0.15, "the slowest press came \(slowest * 1000) ms after the touch")
    }
}
