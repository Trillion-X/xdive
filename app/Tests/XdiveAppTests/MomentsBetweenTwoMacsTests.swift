import AppKit
import CoreVideo
import MomentMaker
import SwiftUI
import Testing
import struct XdiveRoomKit.RoomFragmentLink
import struct XdiveRoomKit.RoomPersonKey
@testable import MomentStage
@testable import XdiveApp
@testable import XdiveClient

/// The real way, there and back: two services in two throwaway homes on two ports, two of the app's own rooms joined through
/// the real server with real sealed connections, and the real stage on both sides. Runs when `XDIVE_TEST_SERVICE` names the
/// service's program. No window is on a display, and sounds are only written down.
@Suite(.serialized) @MainActor struct MomentsBetweenTwoMacsTests {
    /// Shares a screen that never changes, so that nothing of the display is recorded.
    private final class NoScreen: ActorSurfaceBufferCaptureBackend, @unchecked Sendable {
        let hidesPasswords = true
        func listWindowCandidates() async -> [ActorSurfaceWindowCandidate] { [] }
        func startWindowBufferStream(actorID: String, candidate: ActorSurfaceWindowCandidate, maxEdgePx: Int, maxFPS: Int,
                                     onBuffer: @escaping @Sendable (CVPixelBuffer, UInt64) -> Void, onEnded: @escaping @Sendable (String) -> Void) async -> ActorSurfaceStreamToken? { nil }
        func startDisplayBufferStream(actorID: String, displayID: CGDirectDisplayID, label: String, maxEdgePx: Int, maxFPS: Int, keepOut: ScreenKeepOutInputs,
                                      onBuffer: @escaping @Sendable (CVPixelBuffer, UInt64) -> Void, onEnded: @escaping @Sendable (String) -> Void) async -> ActorSurfaceStreamToken? {
            ActorSurfaceStreamToken {}
        }
    }

    @MainActor private final class Mac {
        let home: URL
        let app = MadeUpApp()
        /// Where this person's pointer is, from the top left of their screen. A game's hand moves it. Nil: it is this computer's own.
        final class Hand { var at: CGPoint? = CGPoint(x: 400, y: 300) }
        let hand = Hand()
        let moments: Moments
        let stage: MomentStage
        let room: RoomVideoSender
        private let service = Process()
        private var heard: URLSessionWebSocketTask?

        init(_ name: String, service executable: String, port: Int, on place: CGRect? = nil) throws {
            home = FileManager.default.temporaryDirectory.appendingPathComponent("two-macs-\(name)-\(UUID().uuidString.prefix(6))")
            try FileManager.default.createDirectory(at: home.appendingPathComponent(".xdive"), withIntermediateDirectories: true)
            // A path for a socket is at most 104 letters.
            let socket = "/tmp/two-macs-\(UUID().uuidString.prefix(8)).sock"
            service.executableURL = URL(fileURLWithPath: executable)
            service.arguments = ["--socket", socket, "--http-host", "127.0.0.1", "--http-port", "\(port)", "--no-native-engines"]
            service.environment = ["HOME": home.path, "PATH": "/usr/bin:/bin", "XDIVE_SKIP_URL_FILE": "1", "XDIVE_VOICE_MUTE_LOCAL_TTS": "1", "TMPDIR": NSTemporaryDirectory()]
            service.currentDirectoryURL = home
            service.standardOutput = FileHandle.nullDevice
            service.standardError = FileHandle.nullDevice
            try service.run()
            app.answer = { try await BrainControlSocketClient.send(socketPath: socket, payload: $0, timeoutSeconds: 8) }
            // The app itself takes the name from this Mac's account when nobody wrote one.
            var around = app.moments.app
            around.facts = { ["my_name": name.capitalized] }
            let (hand, screen) = (hand, place ?? MomentsOnTheRealPageTests.nowhere())
            (moments, stage) = try MomentsOnTheRealPageTests.real(app, around: around, on: place, mouse: { hand.at.map { CGPoint(x: screen.minX + $0.x, y: screen.maxY - $0.y) } ?? NSEvent.mouseLocation })
            if place == nil { moments.friends.panel.show = { _ in } }
            moments.friends.panel.screen = { screen }
            moments.friends.panel.icon = { nil }
            moments.friends.panel.typing = { nil }
            room = RoomVideoSender(captureBackend: NoScreen(), personKeyFile: home.appendingPathComponent("me.json"), guestKeys: home.appendingPathComponent("guests"))
            moments.friends.meet([room])
            listen(port)
        }

        private func listen(_ port: Int) {
            let task = URLSession.shared.webSocketTask(with: URL(string: "ws://127.0.0.1:\(port)/ws")!)
            task.maximumMessageSize = 8 << 20
            heard = task
            task.resume()
            Task { [weak self] in
                while let message = try? await task.receive() {
                    guard case .string(let text) = message, let all = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any],
                          let type = all["type"] as? String, let self else { continue }
                    if type.hasPrefix("moment") || type == "state" {
                        moments.hear(type, all)
                    }
                }
                guard let self, service.isRunning else { return }
                try? await Task.sleep(for: .milliseconds(200))
                listen(port)
            }
        }

        /// The panel this person's game stands on.
        var panel: NSRect { stage.live.first?.panel?.frame ?? .zero }

        /// The pointer goes there, as the person's mouse would take it. No real mouse is touched.
        func point(_ x: CGFloat, _ y: CGFloat) {
            hand.at = CGPoint(x: x, y: y)
            stage.mouseChanged()
        }

        /// A press there, straight into the panel: this computer has one real pointer, and the other person's hand has that.
        func press(_ x: CGFloat, _ y: CGFloat) async {
            point(x, y)
            guard let panel = stage.live.first?.panel else { return }
            for (kind, wait) in [(NSEvent.EventType.leftMouseDown, 50), (.leftMouseUp, 20)] {
                let event = NSEvent.mouseEvent(with: kind, location: CGPoint(x: x, y: panel.frame.height - y), modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                               windowNumber: panel.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: kind == .leftMouseDown ? 1 : 0)
                if let event { panel.sendEvent(event) }
                try? await Task.sleep(for: .milliseconds(wait))
            }
        }

        func picture() async -> NSImage? {
            guard let web = stage.live.first?.webView else { return nil }
            return try? await web.takeSnapshot(configuration: nil)
        }

        func close() {
            room.stop()
            stage.shutDown()
            service.terminate()
            heard?.cancel()
            app.forget()
            try? FileManager.default.removeItem(at: home)
        }
    }

    private static func freePort() -> Int { Int.random(in: 42_000..<58_000) }

    /// The server of the rooms, as it ships, on this computer only.
    private func relay(_ port: Int) throws -> Process {
        let script = URL(fileURLWithPath: #filePath).appendingPathComponent("../../../../tools/share-live-screens-and-surfaces/do-work/signal_server.mjs").standardizedFileURL
        let node = Process()
        node.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        node.arguments = ["node", script.path, "--host", "127.0.0.1", "--port", "\(port)"]
        // Whatever holds this program's own output open would keep a test run waiting that is over.
        node.standardOutput = FileHandle.nullDevice
        node.standardError = FileHandle.nullDevice
        try node.run()
        return node
    }

    private func call(_ url: String, _ body: [String: Any]) async throws -> [String: Any] {
        var request = URLRequest(url: URL(string: url)!)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        return try JSONSerialization.jsonObject(with: try await URLSession.shared.data(for: request).0) as? [String: Any] ?? [:]
    }

    /// Juno opens a room, and Maya comes by a link that says whose it is.
    private func open(_ juno: Mac, _ port: Int) async throws -> RoomFragmentLink {
        let origin = "http://127.0.0.1:\(port)"
        let asks: [String: Any] = ["host_actor": "juno", "host_computer_id": "juno-mac", "display_name": "Juno",
                                   "invites": [["actor_id": "maya", "actor_kind": "person", "display_name": "Maya", "acl_mode": "draw"]]]
        var opened: [String: Any] = [:]
        for _ in 0..<100 where opened["room_id"] == nil {
            opened = (try? await call("\(origin)/rooms", asks)) ?? [:]
            if opened["room_id"] == nil { try? await Task.sleep(for: .milliseconds(200)) }
        }
        let roomID = try #require(opened["room_id"] as? String), key = Data((0..<32).map { _ in UInt8.random(in: 0...255) })
        let pass = try #require(((opened["invites"] as? [String: Any])?["maya"] as? [String: Any])?["token"] as? String)
        let link = try RoomFragmentLink(roomID: roomID, token: pass, keyData: key, hostFingerprint: Self.fingerprint(in: juno.home), origin: URL(string: origin)!, scheme: "http")
        #expect(await juno.room.start(target: .init(signalOrigin: URL(string: origin)!, roomID: roomID, surfaceID: "surf-1", actorID: "juno", hostToken: try #require(opened["host_token"] as? String),
                                                     e2eeKey: link.keyBase64URL, scopeID: "entire_screen", scopeTarget: nil), onStopped: { _ in }))
        return link
    }

    /// The first friend the service of this one knows.
    private func here(_ mac: Mac) async -> MomentFriend? {
        let end = Date(timeIntervalSinceNow: 15)
        while Date() < end {
            if let one = await mac.moments.friends.faces().first { return one }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return nil
    }

    @Test func aMomentGoesThereAndOneComesBack() async throws {
        guard let service = ProcessInfo.processInfo.environment["XDIVE_TEST_SERVICE"], FileManager.default.isExecutableFile(atPath: service) else { return }
        let port = Self.freePort()
        let server = try relay(port)
        defer { server.terminate() }
        let juno = try Mac("juno", service: service, port: Self.freePort()), maya = try Mac("maya", service: service, port: Self.freePort())
        defer { juno.close(); maya.close() }

        let link = try await open(juno, port)
        maya.room.join(link) { _ in }
        #expect(await juno.app.until(40) { juno.room.friends.map(\.name) == ["Maya"] && maya.room.friends.map(\.name) == ["Juno"] }, "they never met")
        #expect(juno.room.friends.first?.key != nil && maya.room.friends.first?.key != nil, "each proved a key that lasts")
        let toMaya = try #require(await here(juno)), toJuno = try #require(await here(maya))
        #expect(toMaya.name == "Maya" && toJuno.name == "Juno")

        // There: asked first, and nothing before the yes.
        let planes = MomentValue(any: try #require((Moments.rows["moments"] as? [String: Any])?["gravity-hiccup"]))
        juno.moments.makerOpen = true
        juno.moments.maker.send(MomentItem(moment: planes))
        #expect(await juno.app.until { juno.moments.maker.card?.friends?.isEmpty == false })
        let sending = try #require(juno.moments.maker.card)
        var pressed = ProcessInfo.processInfo.systemUptime
        sending.send(to: toMaya)
        #expect(await maya.app.until(10) { !maya.moments.friends.cards.isEmpty }, "no card")
        print("MEASURED from Send to the card on the other Mac: \(Int((ProcessInfo.processInfo.systemUptime - pressed) * 1000)) ms")
        #expect(maya.moments.friends.cards[0].by == "Juno" && maya.moments.running.isEmpty && maya.app.sounds.held.isEmpty)
        let card = maya.moments.friends.cards[0]
        let always = try #require(card.choices.first { $0.id == "always" })
        #expect(always.words == "Always from Juno")
        maya.moments.friends.answer(card, always)
        #expect(await maya.app.until(20) { maya.moments.friends.playing.first?.by == "Juno" && maya.stage.live.first?.ready == true })
        #expect(await juno.app.until(5) { sending.answers[toMaya.id] == MomentAnswer("Playing for Maya", plays: true) }, "Juno hears it in the place of the press: \(sending.answers)")

        // Escape: gone at once, and Juno hears only that.
        let key2 = ProcessInfo.processInfo.systemUptime
        #expect(maya.moments.stops(escape(key2)))
        let took = (ProcessInfo.processInfo.systemUptime - key2) * 1000
        #expect(took < 17 && !maya.stage.playing && maya.app.sounds.held.isEmpty, "\(took) ms")
        print("MEASURED from Escape to nothing left: \(took) ms")
        #expect(await juno.app.until(5) { sending.answers[toMaya.id]?.words == "Stopped" })
        try? await Task.sleep(for: .seconds(2.2))

        // The yes goes on: now it plays without a question. From Juno's press to Maya's first frame, five times.
        var times: [Int] = [], way: [Int] = [], frame = 0.0
        maya.stage.drawn = { _, _ in frame = ProcessInfo.processInfo.systemUptime }
        for _ in 0..<5 {
            frame = 0
            pressed = ProcessInfo.processInfo.systemUptime
            #expect(await juno.moments.friends.send(planes, to: toMaya))
            var came = 0.0
            #expect(await maya.app.until(15) {
                if came == 0, !maya.moments.friends.playing.isEmpty { came = ProcessInfo.processInfo.systemUptime }
                return frame > 0
            }, "no frame")
            times.append(Int((frame - pressed) * 1000))
            way.append(Int((came - pressed) * 1000))
            #expect(maya.moments.friends.cards.isEmpty, "not asked again")
            maya.moments.friends.stop()
            // More than three in ten seconds from one friend wait their turn. That is a rule, and not what is measured here.
            try? await Task.sleep(for: .seconds(5.1))
        }
        print("MEASURED from Send to the first frame on the other Mac (ms): \(times), of that until it was told to play: \(way)")

        // Back: one that comes to its own end offers it, and Juno is asked like anybody.
        let short = MomentValue(any: ["id": "hello", "name": "Hello", "words": "A hello.", "do": [["text": "Hello", "for": 900]]])
        #expect(await juno.moments.friends.send(short, to: toMaya))
        #expect(await maya.app.until(15) { maya.moments.friends.back?.name == "Juno" }, "nothing to send back")
        maya.moments.friends.sendOneBack()
        #expect(maya.moments.wheel.friend?.id == toJuno.id)
        maya.moments.wheel.number(1)
        #expect(await juno.app.until(10) { juno.moments.friends.cards.first?.by == "Maya" }, "it never came back: \(maya.app.notes)")

        // "Stop everything from Juno" takes the yes back.
        #expect(await juno.moments.friends.send(planes, to: toMaya))
        #expect(await maya.app.until(10) { !maya.moments.friends.playing.isEmpty })
        maya.moments.friends.stopEverything(from: toJuno.id)
        #expect(maya.moments.running.isEmpty)
        try? await Task.sleep(for: .milliseconds(500))
        #expect(await juno.moments.friends.send(planes, to: toMaya))
        #expect(await maya.app.until(10) { maya.moments.friends.cards.first?.by == "Juno" }, "asked again")

        // A game sends how it stands on the fast lane. It is a moment like the others, from the person who was checked.
        var stands: [(from: String, step: Int)] = []
        maya.room.onMoment = { if $2["say"] as? String == "game" { stands.append(($1, $2["step"] as? Int ?? 0)) } }
        let juno2 = try #require(maya.room.friends.first).id, maya2 = try #require(juno.room.friends.first).id
        for step in 1...20 {
            juno.room.tell(["type": "moment", "say": "game", "step": step], to: maya2, lane: "cursor")
            try? await Task.sleep(for: .milliseconds(16))
        }
        #expect(await maya.app.until(5) { stands.last?.step == 20 }, "\(stands)")
        #expect(stands.allSatisfy { $0.from == juno2 })

        // Maya leaves: nobody is there any more.
        maya.room.stop()
        #expect(await juno.app.until(20) { juno.room.friends.isEmpty })
    }

    /// Juno's half of a try over a real network: Maya is a browser on another computer, which gets the link from this folder
    /// and presses what a person would press. Runs only when `XDIVE_TWO_MACS` names the folder.
    @Test func aFriendOnAnotherComputerGetsItAndSendsOneBack() async throws {
        let around = ProcessInfo.processInfo.environment
        guard let folder = around["XDIVE_TWO_MACS"], let service = around["XDIVE_TEST_SERVICE"] else { return }
        let port = 47_831
        let server = try relay(port)
        defer { server.terminate() }
        let juno = try Mac("juno", service: service, port: Self.freePort())
        defer { juno.close() }
        let link = try await open(juno, port), file = URL(fileURLWithPath: folder).appendingPathComponent("link")
        let words = "http://127.0.0.1:\(port)/r/\(link.roomID)#t=\(link.token)&k=\(link.keyBase64URL)&f=\(link.hostFingerprint ?? "")"
        try words.write(to: file, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: file) }
        #expect(await juno.app.until(150) { juno.room.friends.map(\.name) == ["Maya"] }, "nobody came")
        let toMaya = try #require(await here(juno))

        // Long enough that a slow computer still has it on when she presses Escape. The same kind as the short ones below: her
        // "Always" is for what the card said, and nothing more.
        let long = MomentValue(any: ["id": "long", "name": "Long", "words": "A long hello.", "do": [["text": "Hello", "for": 15000]]])
        juno.moments.makerOpen = true
        juno.moments.maker.send(MomentItem(moment: long))
        #expect(await juno.app.until { juno.moments.maker.card?.friends?.isEmpty == false })
        let sending = try #require(juno.moments.maker.card)
        sending.send(to: toMaya)
        // She says "Always", looks at it, and presses Escape.
        #expect(await juno.app.until(30) { sending.answers[toMaya.id]?.plays == true }, "\(sending.answers)")
        #expect(await juno.app.until(30) { sending.answers[toMaya.id]?.words == "Stopped" }, "\(sending.answers)")

        // From here on it plays without a question: from the press until Juno reads "Playing for Maya", there and back.
        let short = MomentItem(moment: MomentValue(any: ["id": "hello", "name": "Hello", "words": "A hello.", "do": [["text": "Hello", "for": 900]]]))
        juno.moments.maker.send(short)
        #expect(await juno.app.until { juno.moments.maker.card !== sending && juno.moments.maker.card?.friends?.isEmpty == false })
        let again = try #require(juno.moments.maker.card)
        var times: [Int] = []
        for _ in 0..<5 {
            try? await Task.sleep(for: .seconds(5.1))
            let pressed = ProcessInfo.processInfo.systemUptime
            again.send(to: toMaya)
            #expect(await juno.app.until(15) { again.answers[toMaya.id]?.plays == true }, "\(again.answers)")
            times.append(Int((ProcessInfo.processInfo.systemUptime - pressed) * 1000))
        }
        print("MEASURED between two Macs, from Send to “Playing for Maya” (ms): \(times)")

        // She presses "Send one back". Juno is asked, says yes, and it plays here with her name.
        #expect(await juno.app.until(40) { juno.moments.friends.cards.first?.by == "Maya" }, "nothing came back: \(juno.app.notes)")
        let card = try #require(juno.moments.friends.cards.first)
        #expect(juno.moments.running.isEmpty && juno.app.sounds.held.isEmpty, "nothing before the yes")
        juno.moments.friends.answer(card, try #require(card.choices.first))
        #expect(await juno.app.until(20) { juno.moments.friends.playing.first?.by == "Maya" && juno.stage.live.first?.ready == true })
        #expect(juno.moments.stops(escape(ProcessInfo.processInfo.systemUptime)) && !juno.stage.playing)
        // Time for "Stopped" to reach her.
        try? await Task.sleep(for: .seconds(4))
    }

    /// Two desktops side by side on a real display that nobody uses, with a hand that has its pointer and a film of it. Only
    /// where `XDIVE_GAME_HAND` names the program that presses and films (`scripts/check-moments/game/desk.swift`).
    @MainActor private final class Desk {
        let left, right: CGRect
        private let program: URL, out: URL
        private var windows: [NSWindow] = []

        init?() {
            let around = ProcessInfo.processInfo.environment
            guard let hand = around["XDIVE_GAME_HAND"], let films = around["XDIVE_GAME_FILMS"], let all = NSScreen.main?.visibleFrame else { return nil }
            (program, out) = (URL(fileURLWithPath: hand), URL(fileURLWithPath: films))
            let wide = (all.width / 2).rounded(.down) - 2
            left = CGRect(x: all.minX, y: all.maxY - min(all.height, wide * 0.625), width: wide, height: min(all.height, wide * 0.625))
            right = left.offsetBy(dx: wide + 4, dy: 0)
            // An app hands real clicks and keys to its windows. A test program doesn't, by itself.
            // So the app's own loop runs, begun from the run loop: begun from a task, no other task would get its turn.
            NSApplication.shared.setActivationPolicy(.accessory)
            guard !NSApplication.shared.isRunning else { return }
            RunLoop.main.perform { MainActor.assumeIsolated { NSApplication.shared.run() } }
            CFRunLoopWakeUp(CFRunLoopGetMain())
        }

        func ground(_ name: String, _ place: CGRect, _ colours: [Color]) {
            show(ZStack(alignment: .bottomLeading) {
                LinearGradient(colors: colours, startPoint: .topLeading, endPoint: .bottomTrailing)
                Text(name).font(.system(size: 13, weight: .semibold)).foregroundStyle(.white.opacity(0.8)).padding(10)
            }, place, .normal)
        }

        @discardableResult func show(_ view: some View, _ place: CGRect, _ level: NSWindow.Level) -> NSWindow {
            let window = NSPanel(contentRect: place, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.hidesOnDeactivate = false
            window.level = level
            window.contentView = NSHostingView(rootView: view)
            window.setFrame(place, display: true)
            window.orderFrontRegardless()
            windows.append(window)
            return window
        }

        /// The maker with the row's card open, over Juno's desktop as the menu would be.
        func maker(_ model: MomentMakerModel) -> NSWindow {
            let size = CGSize(width: min(548, left.width - 20), height: min(560, left.height - 20))
            return show(MomentMakerPanel(model: model, size: size).background(Color(nsColor: .windowBackgroundColor)), CGRect(x: left.minX + 10, y: left.maxY - size.height - 10, width: size.width, height: size.height), .floating)
        }

        private func start(_ words: [String]) throws -> Process {
            let run = Process()
            (run.executableURL, run.arguments) = (program, words)
            let log = out.appendingPathComponent("desk-\(Int(Date().timeIntervalSince1970 * 1000)).txt")
            FileManager.default.createFile(atPath: log.path, contents: nil)
            let file = try FileHandle(forWritingTo: log)
            (run.standardOutput, run.standardError) = (file, file)
            try run.run()
            return run
        }

        func click(_ what: String, in program: String = "\(ProcessInfo.processInfo.processIdentifier)") async throws -> Bool {
            let run = try start(["click", program, what])
            while run.isRunning { try await Task.sleep(for: .milliseconds(20)) }
            return run.terminationStatus == 0
        }

        func film(_ name: String) async throws -> () async throws -> Void {
            let run = try start(["film", out.appendingPathComponent("\(name).mp4").path])
            try await Task.sleep(for: .seconds(2))
            return {
                run.interrupt()
                while run.isRunning { try await Task.sleep(for: .milliseconds(50)) }
            }
        }

        /// The real pointer, from the top left of a desktop.
        func point(_ x: CGFloat, _ y: CGFloat, on place: CGRect, _ kinds: [CGEventType] = [.mouseMoved]) async {
            let tall = CGDisplayBounds(CGMainDisplayID()).height
            for kind in kinds {
                let event = CGEvent(mouseEventSource: nil, mouseType: kind, mouseCursorPosition: CGPoint(x: place.minX + x, y: tall - place.maxY + y), mouseButton: .left)
                if kind != .mouseMoved { event?.setIntegerValueField(.mouseEventClickState, value: 1) }
                event?.post(tap: .cghidEventTap)
                if kinds.count > 1 { try? await Task.sleep(for: .milliseconds(40)) }
            }
        }

        func press(_ x: CGFloat, _ y: CGFloat, on place: CGRect) async { await point(x, y, on: place, [.mouseMoved, .leftMouseDown, .leftMouseUp]) }

        func type(_ letters: String) async {
            for letter in letters {
                for down in [true, false] {
                    let event = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: down), text = Array(String(letter).utf16)
                    event?.flags = []
                    event?.keyboardSetUnicodeString(stringLength: text.count, unicodeString: text)
                    event?.post(tap: .cghidEventTap)
                    try? await Task.sleep(for: .milliseconds(40))
                }
            }
        }

        func close() { windows.forEach { $0.close() } }
    }

    /// What the starter's computer tells the others, listened to: where the ball is, so that a hand can play, and how much it is.
    @MainActor private final class Heard {
        private(set) var ball = CGPoint(x: 0.5, y: 0.5), keys: [String] = [], seconds: [Int: Int] = [:]
        private var piece = -1

        func listen(to mac: Mac) {
            let friends = mac.moments.friends, tell = friends.tellRoom
            friends.tellRoom = { [weak self] in
                self?.hear($1)
                tell($0, $1, $2)
            }
        }

        private func hear(_ message: [String: Any]) {
            guard message["say"] as? String == "game" else { return }
            seconds[Int(ProcessInfo.processInfo.systemUptime), default: 0] += (try? JSONSerialization.data(withJSONObject: message))?.count ?? 0
            keys += (message["keys"] as? [String] ?? []) + ((message["key"] as? String).map { [$0] } ?? [])
            for one in message["out"] as? [[String: Any]] ?? [] where one["c"] as? String == "show" && one["thing"] as? String == "ball" { piece = one["piece"] as? Int ?? piece }
            let spots = (message["p"] as? [NSNumber] ?? []).map(\.intValue)
            var number = 0
            for at in stride(from: 0, to: spots.count - 5, by: 6) {
                number += spots[at]
                if number == piece { ball = CGPoint(x: Double(spots[at + 1]) / 10000, y: Double(spots[at + 2]) / 10000) }
            }
        }
    }

    /// Juno's hand, a good one: it goes where the ball is, or hauls. On a desk it is the real pointer.
    @MainActor private struct Hand {
        var at = CGPoint(x: 0.5, y: 0.5), pressed = 0.0

        mutating func plays(_ id: String, _ t: Double, _ juno: Mac, _ ball: CGPoint, on desk: Desk?) async {
            let size = juno.panel.size
            guard size.width > 0 else { return }
            at = CGPoint(x: at.x + (ball.x - at.x) * 0.4, y: at.y + (ball.y - at.y) * 0.4)
            let spot = id == "penalty-dock" ? CGPoint(x: size.width * at.x, y: size.height * 0.9) : CGPoint(x: size.width * 0.09, y: size.height * (id == "tug" ? 0.55 : at.y))
            if id == "tug" {
                guard t > 3, t - pressed > 0.26 else { return }
                pressed = t
                if let desk { await desk.press(spot.x, spot.y, on: desk.left) } else { await juno.press(spot.x, spot.y) }
            } else if let desk {
                await desk.point(spot.x, spot.y, on: desk.left)
            } else {
                juno.point(spot.x, spot.y)
            }
        }
    }

    /// Games from the click on a face to their end, between two of the app's rooms. On a desk (`Desk`) both screens are real, the
    /// face and Play are pressed with the real pointer, that pointer is Juno's hand, and each game is filmed. Elsewhere it plays
    /// `sea-pong` where nobody sees it.
    @Test func aGameFromTheClickOnAFaceToItsEnd() async throws {
        let around = ProcessInfo.processInfo.environment
        guard let service = around["XDIVE_TEST_SERVICE"], FileManager.default.isExecutableFile(atPath: service) else { return }
        let desk = Desk(), port = Self.freePort()
        defer { desk?.close() }
        desk.map { $0.ground("Juno’s Mac", $0.left, [.indigo, .cyan]) }
        desk.map { $0.ground("Maya’s Mac", $0.right, [.purple, .orange]) }
        let server = try relay(port)
        defer { server.terminate() }
        let juno = try Mac("juno", service: service, port: Self.freePort(), on: desk?.left), maya = try Mac("maya", service: service, port: Self.freePort(), on: desk?.right)
        defer { juno.close(); maya.close() }
        let link = try await open(juno, port)
        maya.room.join(link) { _ in }
        #expect(await juno.app.until(40) { juno.room.friends.map(\.name) == ["Maya"] && maya.room.friends.map(\.name) == ["Juno"] }, "they never met")
        let toMaya = try #require(await here(juno))
        let said = (juno: Heard(), maya: Heard())
        said.juno.listen(to: juno)
        said.maya.listen(to: maya)
        if desk != nil { juno.hand.at = nil }

        var drawn: [String: Double] = [:]
        juno.stage.drawn = { _, _ in drawn["juno"] = drawn["juno"] ?? ProcessInfo.processInfo.systemUptime }
        maya.stage.drawn = { _, _ in drawn["maya"] = drawn["maya"] ?? ProcessInfo.processInfo.systemUptime }
        /// From the click on Maya's face to the first picture on both.
        func begin(_ id: String) async throws {
            let row = MomentValue(any: try #require((Moments.rows["moments"] as? [String: Any])?[id]))
            var menu: NSWindow?
            if let desk {
                juno.moments.makerOpen = true
                juno.moments.maker.send(MomentItem(moment: row))
                #expect(await juno.app.until { juno.moments.maker.card?.friends?.isEmpty == false })
                menu = desk.maker(juno.moments.maker)
                #expect(try await desk.click("Maya"), "no face to press")
            } else {
                #expect(await juno.moments.friends.send(row, to: toMaya))
            }
            #expect(await maya.app.until(10) { maya.moments.friends.cards.first?.game != nil }, "no card: \(juno.app.notes)")
            #expect(juno.moments.running.isEmpty && maya.moments.running.isEmpty, "nothing before the yes")
            drawn = [:]
            var yes = 0.0
            if let desk {
                async let pressed = desk.click("Play")
                _ = await maya.app.until(20) { maya.moments.friends.cards.isEmpty }
                yes = ProcessInfo.processInfo.systemUptime
                #expect(try await pressed, "no Play to press")
            } else {
                let card = try #require(maya.moments.friends.cards.first)
                yes = ProcessInfo.processInfo.systemUptime
                maya.moments.friends.answer(card, try #require(card.choices.first))
            }
            #expect(await maya.app.until(20) { drawn.count == 2 }, "no first frame: \(drawn.keys)")
            menu?.close()
            juno.moments.makerOpen = false
            print("MEASURED \(id), from the yes to the first frame (ms): \(drawn.mapValues { Int(($0 - yes) * 1000) })")
        }

        for id in desk == nil ? ["sea-pong"] : (around["XDIVE_GAMES"] ?? "sea-pong tug penalty-dock").split(separator: " ").map(String.init) {
            let filmed = try await desk?.film(id)
            try await begin(id)
            let began = ProcessInfo.processInfo.systemUptime
            var pressed = 0.0, hand = Hand()
            while !juno.moments.running.isEmpty || !maya.moments.running.isEmpty {
                let t = ProcessInfo.processInfo.systemUptime - began, theirs = maya.panel.size
                guard t < 120 else { break }
                await hand.plays(id, t, juno, said.juno.ball, on: desk)
                // Maya's hand gets tired: each game ends by its score.
                switch id {
                case "sea-pong": maya.point(theirs.width * 0.9, theirs.height * (t < 14 ? hand.at.y : 0.12))
                case "tug" where t > 3 && t - pressed > 0.6: pressed = t; await maya.press(theirs.width * 0.91, theirs.height * 0.55)
                case "penalty-dock" where t > 3 && t - pressed > 2.6: pressed = t; await maya.press(theirs.width * 0.5, theirs.height * 0.3)
                default: break
                }
                try? await Task.sleep(for: .milliseconds(12))
            }
            #expect(juno.moments.running.isEmpty && maya.moments.running.isEmpty, "\(id) never ended")
            print("MEASURED \(id): \(Int(ProcessInfo.processInfo.systemUptime - began)) s, bytes in the busiest second before sealing: Juno \(said.juno.seconds.values.max() ?? 0), Maya \(said.maya.seconds.values.max() ?? 0)")
            try? await Task.sleep(for: .seconds(2))
            try await filmed?()
        }
        if let desk { try await lettersStayWithTheAppTheyAreTypedIn(desk, juno, maya, said.maya, begin) }

        // Another one, and Escape on one computer ends it on both.
        try await begin("sea-pong")
        try? await Task.sleep(for: .seconds(2))
        let pressed = ProcessInfo.processInfo.systemUptime
        #expect(maya.moments.stops(escape(pressed)) && !maya.stage.playing)
        #expect(await juno.app.until(8) { juno.moments.running.isEmpty && !juno.stage.playing }, "still on at the starter's")
        print("MEASURED from Escape to nothing left on both (ms): \(Int((ProcessInfo.processInfo.systemUptime - pressed) * 1000))")
    }

    /// Maya guesses what Juno draws, by typing. With a real keyboard: what she types into another program never leaves her Mac,
    /// before she has pressed the judge and after she went back to that program.
    private func lettersStayWithTheAppTheyAreTypedIn(_ desk: Desk, _ juno: Mac, _ maya: Mac, _ said: Heard, _ begin: (String) async throws -> Void) async throws {
        let filmed = try await desk.film("letters"), note = juno.home.appendingPathComponent("note.txt"), editor = "com.apple.TextEdit"
        try Data("A note: ".utf8).write(to: note)
        try await begin("draw-and-guess")
        maya.hand.at = nil
        defer { maya.hand.at = CGPoint(x: 400, y: 300) }
        _ = try await NSWorkspace.shared.open([note], withApplicationAt: URL(fileURLWithPath: "/System/Applications/TextEdit.app"), configuration: .init())
        #expect(try await desk.click("AXTextArea", in: editor), "no other program to type in")
        await desk.type("hello")
        try? await Task.sleep(for: .seconds(1))
        #expect(said.keys.isEmpty, "typed elsewhere before a click into the game: \(said.keys)")

        await desk.press(desk.right.width * 0.055, desk.right.height * 0.912, on: desk.right)
        try? await Task.sleep(for: .milliseconds(500))
        await desk.type("d")
        #expect(await maya.app.until(5) { said.keys.contains("d") }, "typed into the game: \(said.keys)")

        #expect(try await desk.click("AXTextArea", in: editor))
        let before = said.keys
        await desk.type("secret")
        try? await Task.sleep(for: .seconds(1))
        #expect(said.keys == before, "typed elsewhere after the game: \(said.keys)")
        print("MEASURED letters that left Maya's Mac: \(said.keys)")
        #expect(maya.moments.stops(escape(ProcessInfo.processInfo.systemUptime)))
        #expect(await juno.app.until(8) { juno.moments.running.isEmpty })
        NSRunningApplication.runningApplications(withBundleIdentifier: editor).forEach { $0.forceTerminate() }
        try await filmed()
    }

    /// The same games with the friend on another computer, in a browser. This end is Juno: it writes the way in to the folder
    /// `XDIVE_GAME_TWO_MACS`, waits for Maya's yes to each game, moves Juno's pointer, and keeps Juno's screen as pictures
    /// named by the clock. On a desk Maya's browser stands beside Juno's screen, and one film shows both.
    @Test func aGameWithAFriendInABrowserOnAnotherComputer() async throws {
        let around = ProcessInfo.processInfo.environment
        guard let folder = around["XDIVE_GAME_TWO_MACS"].map({ URL(fileURLWithPath: $0) }), let service = around["XDIVE_TEST_SERVICE"] else { return }
        let port = 47_831, desk = Desk(), said = Heard()
        defer { desk?.close() }
        let server = try relay(port)
        defer { server.terminate() }
        let juno = try Mac("juno", service: service, port: Self.freePort(), on: desk?.left)
        defer { juno.close() }
        said.listen(to: juno)
        if let desk {
            desk.ground("Juno’s Mac", desk.left, [.indigo, .cyan])
            juno.hand.at = nil
            let top = CGDisplayBounds(CGMainDisplayID()).height - desk.right.maxY
            try "\(Int(desk.right.minX)) \(Int(top)) \(Int(desk.right.width)) \(Int(desk.right.height))".write(to: folder.appendingPathComponent("desk"), atomically: true, encoding: .utf8)
        }
        let link = try await open(juno, port), pictures = folder.appendingPathComponent("juno")
        try FileManager.default.createDirectory(at: pictures, withIntermediateDirectories: true)
        let words = "http://127.0.0.1:\(port)/r/\(link.roomID)#t=\(link.token)&k=\(link.keyBase64URL)&f=\(link.hostFingerprint ?? "")"
        try words.write(to: folder.appendingPathComponent("link"), atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: folder.appendingPathComponent("link")) }
        #expect(await juno.app.until(300) { juno.room.friends.map(\.name) == ["Maya"] }, "nobody came")
        let toMaya = try #require(await here(juno))
        var drawn: Double?
        juno.stage.drawn = { _, _ in drawn = drawn ?? Date().timeIntervalSince1970 }
        for id in (around["XDIVE_GAMES"] ?? "sea-pong tug penalty-dock").split(separator: " ").map(String.init) {
            let row = try #require((Moments.rows["moments"] as? [String: Any])?[id])
            drawn = nil
            let filmed = try await desk?.film("browser-\(id)")
            #expect(await juno.moments.friends.send(MomentValue(any: row), to: toMaya))
            #expect(await juno.app.until(90) { !juno.moments.running.isEmpty }, "no yes to \(id)")
            let began = ProcessInfo.processInfo.systemUptime
            var kept = 0.0, hand = Hand()
            while !juno.moments.running.isEmpty && ProcessInfo.processInfo.systemUptime - began < 160 {
                let t = ProcessInfo.processInfo.systemUptime - began
                await hand.plays(id, t, juno, said.ball, on: desk)
                if desk == nil, t - kept >= 0.1, let tiff = await juno.picture()?.tiffRepresentation, let png = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]) {
                    kept = t
                    try png.write(to: pictures.appendingPathComponent("\(id)-\(Int(Date().timeIntervalSince1970 * 1000)).png"))
                }
                try? await Task.sleep(for: .milliseconds(12))
            }
            #expect(juno.moments.running.isEmpty, "\(id) never ended")
            print("MEASURED \(id): Juno's first frame at \(Int((drawn ?? 0) * 1000))")
            try? await Task.sleep(for: .seconds(2))
            try await filmed?()
            try? await Task.sleep(for: .seconds(2))
        }
    }

    private static func fingerprint(in home: URL) throws -> String? {
        struct Kept: Decodable { let fingerprint: String }
        let file = home.appendingPathComponent("me.json")
        _ = try RoomPersonKey.kept(in: file)
        return try JSONDecoder().decode(Kept.self, from: Data(contentsOf: file)).fingerprint
    }
}
