import AppKit
import CoreVideo
import MomentMaker
import Testing
import struct XdiveRoomKit.RoomFragmentLink
import struct XdiveRoomKit.RoomPersonKey
@testable import MomentStage
@testable import XdiveApp
@testable import XdiveClient

/// The real way, there and back: two services in two throwaway homes on two ports, two of the app's own rooms joined through
/// the real server with real sealed connections, and the real stage on both sides. Runs when `XDIVE_TEST_DAEMON` names the
/// service's program. No window is on a display, and sounds are only written down.
@Suite(.serialized) @MainActor struct MomentsBetweenTwoMacsTests {
    /// Shares a screen that never changes, so that nothing of the display is recorded.
    private final class NoScreen: ActorSurfaceBufferCaptureBackend, @unchecked Sendable {
        let hidesPasswords = true
        func listWindowCandidates() async -> [ActorSurfaceWindowCandidate] { [] }
        func startWindowBufferStream(actorID: String, candidate: ActorSurfaceWindowCandidate, maxEdgePx: Int, maxFPS: Int,
                                     onBuffer: @escaping @Sendable (CVPixelBuffer) -> Void, onEnded: @escaping @Sendable (String) -> Void) async -> ActorSurfaceStreamToken? { nil }
        func startDisplayBufferStream(actorID: String, displayID: CGDirectDisplayID, label: String, maxEdgePx: Int, maxFPS: Int, keepOut: ScreenKeepOutInputs,
                                      onBuffer: @escaping @Sendable (CVPixelBuffer) -> Void, onEnded: @escaping @Sendable (String) -> Void) async -> ActorSurfaceStreamToken? {
            ActorSurfaceStreamToken {}
        }
    }

    @MainActor private final class Mac {
        let home: URL
        let app = MadeUpApp()
        let moments: Moments
        let stage: MomentStage
        let room: RoomVideoSender
        private let service = Process()
        private var heard: URLSessionWebSocketTask?

        init(_ name: String, daemon: String, port: Int) throws {
            home = FileManager.default.temporaryDirectory.appendingPathComponent("two-macs-\(name)-\(UUID().uuidString.prefix(6))")
            try FileManager.default.createDirectory(at: home.appendingPathComponent(".xdive"), withIntermediateDirectories: true)
            // A path for a socket is at most 104 letters.
            let socket = "/tmp/two-macs-\(UUID().uuidString.prefix(8)).sock"
            service.executableURL = URL(fileURLWithPath: daemon)
            service.arguments = ["--socket", socket, "--http-host", "127.0.0.1", "--http-port", "\(port)", "--no-native-engines"]
            service.environment = ["HOME": home.path, "PATH": "/usr/bin:/bin", "XDIVE_SKIP_URL_FILE": "1", "TMPDIR": NSTemporaryDirectory()]
            service.currentDirectoryURL = home
            service.standardOutput = FileHandle.nullDevice
            service.standardError = FileHandle.nullDevice
            try service.run()
            app.answer = { try await BrainControlSocketClient.send(socketPath: socket, payload: $0, timeoutSeconds: 8) }
            (moments, stage) = try MomentsOnTheRealPageTests.real(app)
            moments.friends.panel.show = { _ in }
            moments.friends.panel.screen = { MomentsOnTheRealPageTests.nowhere() }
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
        node.standardOutput = FileHandle.nullDevice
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
        guard let daemon = ProcessInfo.processInfo.environment["XDIVE_TEST_DAEMON"], FileManager.default.isExecutableFile(atPath: daemon) else { return }
        let port = Self.freePort()
        let server = try relay(port)
        defer { server.terminate() }
        let juno = try Mac("juno", daemon: daemon, port: Self.freePort()), maya = try Mac("maya", daemon: daemon, port: Self.freePort())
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
        guard let folder = around["XDIVE_TWO_MACS"], let daemon = around["XDIVE_TEST_DAEMON"] else { return }
        let port = 47_831
        let server = try relay(port)
        defer { server.terminate() }
        let juno = try Mac("juno", daemon: daemon, port: Self.freePort())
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

    private static func fingerprint(in home: URL) throws -> String? {
        struct Kept: Decodable { let fingerprint: String }
        let file = home.appendingPathComponent("me.json")
        _ = try RoomPersonKey.kept(in: file)
        return try JSONDecoder().decode(Kept.self, from: Data(contentsOf: file)).fingerprint
    }
}
