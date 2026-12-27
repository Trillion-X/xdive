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
    final class ButtonPost: NSObject, EventPoster {
        let button = NSButton()
        var ready = 0.0, arrived = 0.0, touch = 0.0, down = 0.0, reaction = 0.0
        var point = CGPoint.zero
        var done = false
        var deliveries = 0
        func post(_ e: OSEvent, to target: PostTarget) {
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
            Color.clear.onChange(of: place.tip) { _, tip in
                if tip == post.point, post.touch == 0 { post.touch = BuddyModel.now }
            }
        }
    }

    @Test func dispatch() async throws {
        let proof = ProcessInfo.processInfo.environment["PRESS_PROOF"].map { URL(fileURLWithPath: $0) }
        var csv = "actors,distance,trial,arrival_ms,touch_ms,down_ms,reaction_ms\n"
        var early = 0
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
                let rounds = (proof == nil ? 50 : 100) / count
                for trial in 0...rounds {
                    let blocked = trial == rounds
                    for (i, post) in posts.enumerated() {
                        let x = 250 + (trial.isMultiple(of: 2) ? 0 : distance), y = 250 + i * 62
                        post.point = CGPoint(x: Double(x) + 0.5, y: Double(y) + 0.5)
                        post.button.frame = CGRect(x: x - 45, y: 1000 - y - 17, width: 90, height: 34)
                        post.button.title = "Send"
                        post.done = false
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
                    if trial == 1 && distance == 80 { try picture("approach") }
                    for (i, s) in sessions.enumerated() {
                        var cmd = WireCommand(cmdID: "c\(trial)", line: "click \(Int(posts[i].point.x)) \(Int(posts[i].point.y))", frameSeq: 1, mode: "drive")
                        cmd.by = "chat-" + names[i]
                        s.queue = [cmd]
                        posts[i].ready = BuddyModel.now
                        s.pump()
                    }
                    if trial == 1 && distance == 80 { try picture("touch") }
                    let until = BuddyModel.now + 3
                    var first = true
                    repeat {
                        try await Task.sleep(for: .milliseconds(8))
                        frame()
                        if first && trial == 1 && distance == 80 { try picture("reaction") }
                        first = false
                    } while posts.contains(where: { !$0.done || $0.touch == 0 }) && BuddyModel.now < until
                    frame()
                    for (i, p) in posts.enumerated() {
                        try #require(p.done && p.touch > 0 && p.arrived > 0)
                        if blocked {
                            #expect(p.down == 0 && p.reaction == 0 && all[i].clicks == clicks[i])
                            #expect(all[i].says != nil)
                        } else {
                            #expect(p.deliveries == trial + 1 && all[i].clicks == clicks[i] + 1)
                            if p.arrived > p.touch || p.touch > p.down || p.down - p.touch > 0.050 || p.reaction < p.down { early += 1 }
                            let values = [p.arrived, p.touch, p.down, p.reaction].map { String(($0 - p.ready) * 1000) }
                            csv += "\(count),\(distance),\(trial)," + values.joined(separator: ",") + "\n"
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
        #expect(early == 0)
    }
}
