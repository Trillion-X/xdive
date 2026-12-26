import AppKit
import ScreenLookMacChrome
import SwiftUI
import Testing
import WebKit
import MomentMaker
@testable import MomentStage
@testable import XdiveApp
@testable import XdiveClient
import XdiveCore

/// xDive's own service, running in a home that is thrown away. The job says where the program is, and the folder with its tools.
@MainActor final class RealService {
    nonisolated static var program: String? { ProcessInfo.processInfo.environment["XDIVE_SERVICE"] }
    private static var port = 18_800 + Int(ProcessInfo.processInfo.processIdentifier) % 900

    let home = URL(fileURLWithPath: "/tmp/xdive-m-\(UUID().uuidString.prefix(8))")
    var files: URL { home.appendingPathComponent(".xdive") }
    private let port: Int
    private let process = Process()
    private var line: URLSessionWebSocketTask?

    init() async throws {
        Self.port += 1
        port = Self.port
        try FileManager.default.createDirectory(at: files, withIntermediateDirectories: true)
        process.executableURL = URL(fileURLWithPath: try #require(Self.program))
        process.arguments = ["serve", "--port", "\(port)"]
        process.currentDirectoryURL = Moments.player?.deletingLastPathComponent().deletingLastPathComponent()
        process.environment = ["HOME": home.path, "PATH": "/usr/bin:/bin", "XDIVE_PORT": "\(port)", "XDIVE_SKIP_URL_FILE": "1"]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        for _ in 0..<200 {
            if (try? await ask(["op": "status"])) != nil { return }
            try await Task.sleep(for: .milliseconds(50))
        }
        throw URLError(.cannotConnectToHost)
    }

    func ask(_ question: [String: Any]) async throws -> [String: Any] {
        try await BrainControlSocketClient.send(socketPath: files.appendingPathComponent("control-\(port).sock").path, payload: question, timeoutSeconds: 20)
    }

    /// What it sends goes to the moments, as `AppState` hands it on.
    func tells(_ moments: Moments) {
        line?.cancel(with: .normalClosure, reason: nil)
        let line = URLSession(configuration: .ephemeral).webSocketTask(with: URL(string: "ws://127.0.0.1:\(port)/ws")!)
        line.maximumMessageSize = 64 << 20
        self.line = line
        line.resume()
        Task { [weak moments] in
            while let message = try? await line.receive() {
                guard case .string(let words) = message, let said = try? JSONSerialization.jsonObject(with: Data(words.utf8)) as? [String: Any],
                      let type = said["type"] as? String, type.hasPrefix("moment") || type == "state" else { continue }
                moments?.hear(type, said)
            }
        }
    }

    func stop() {
        line?.cancel(with: .normalClosure, reason: nil)
        process.terminate()
        process.waitUntilExit()
        try? FileManager.default.removeItem(at: home)
    }
}

/// The app with the real service, the real page and the real cursors. Windows stand outside every display, and sounds are
/// only written down.
@MainActor private final class Together {
    let app = MadeUpApp()
    let service: RealService
    let cursors: LiveCursors
    private(set) var moments: Moments
    private(set) var stage: MomentStage
    private var presses = 0.0

    init() async throws {
        service = try await RealService()
        cursors = try serviceSample().overlay.cursors
        app.answer = { [service] in try await service.ask($0) }
        app.realCursors = cursors
        (moments, stage) = try MomentsOnTheRealPageTests.real(app, own: service.files)
        try await begin()
    }

    private func begin() async throws {
        service.tells(moments)
        #expect(await app.until { !self.moments.loved.isEmpty }, "the service never answered")
    }

    /// The app starts again. The service goes on.
    func restart() async throws {
        stage.shutDown()
        (moments, stage) = try MomentsOnTheRealPageTests.real(app, own: service.files)
        try await begin()
    }

    func play(_ id: String) async throws { moments.host.play(try await moments.keeper.moment(id).value, .now) }

    /// Waits for its page, a little more, and gives what it shows.
    func look(_ name: String, after ms: Int = 1_500) async throws -> NSBitmapImageRep {
        #expect(await app.until(15) { self.stage.live.first?.ready == true }, "\(name): the page never got ready. \(app.notes)")
        try await Task.sleep(for: .milliseconds(ms))
        return try await MomentsOnTheRealPageTests.shot(try #require(stage.live.first).webView, as: name)
    }

    /// Escape, and then the service has heard of it. Says how long the key took to empty the screen.
    func escapes(_ name: String) async -> Double {
        presses += 1
        let heard = app.heard("moments_stop").count, key = ProcessInfo.processInfo.systemUptime
        #expect(moments.stops(escape(key + presses / 1_000)))
        let took = (ProcessInfo.processInfo.systemUptime - key) * 1_000
        #expect(!stage.playing && !moments.isOn && app.sounds.held.isEmpty && cursors.yours == nil, "\(name) is still there")
        #expect(await app.until { self.app.heard("moments_stop").count > heard })
        try? await Task.sleep(for: .milliseconds(150))
        let running = try? await service.ask(["op": "moments_find", "words": "nothing at all"])["running"] as? [Any]
        #expect(running?.isEmpty == true, "\(name) still runs for the service")
        return took
    }

    func end() {
        stage.shutDown()
        service.stop()
        app.forget()
    }
}

@MainActor private func serviceSample() throws -> AppState {
    _ = NSApplication.shared
    UserDefaults.standard.register(defaults: ["NSAutoFillHeuristicsEnabled": false])  // As in `hidden`.
    let suite = "ai.xdive.tests.moments-with-the-service"
    let store = try #require(UserDefaults(suiteName: suite))
    store.removePersistentDomain(forName: suite)
    let state = AppState(store: store)
    state.keyIsSaved = { _ in true }
    state.status = .connected
    state.actors = [ActorSeen(id: "moments:1", name: "Ada", voice: nil, working_on: "Reviewing", speaking: false, provider: "claude", on_call: true)]
    return state
}

@Suite(.serialized, .enabled(if: RealService.program != nil)) @MainActor struct MomentsWithTheServiceTests {
    @Test func eachOfTheEightFavouritesPlaysFromTheWheelAndEscapeEndsIt() async throws {
        let all = try await Together()
        defer { all.end() }
        #expect(all.moments.loved.count == 8)
        var slowest = 0.0
        for number in 1...8 {
            let id = all.moments.loved[number - 1].id
            all.moments.openWheel()
            try #require(all.app.numbers).press(number)
            #expect(await all.app.until { !all.moments.running.isEmpty }, "\(id) never came. \(all.app.notes)")
            let bits = try await all.look("favourite-\(number)-\(id)")
            #expect(MomentsOnTheRealPageTests.colours(bits).count > 5, "\(id) shows nothing")
            slowest = max(slowest, await all.escapes(id))
        }
        print("MEASURED eight favourites, from Escape to an empty screen, the slowest: \(slowest) ms. Notes: \(all.app.notes)")
        #expect(slowest < 50)
    }

    @Test func everyMomentAboutThePersonsCursorMovesIt() async throws {
        let all = try await Together()
        defer { all.end() }
        let ids = (Moments.rows["moments"] as? [String: [String: Any]] ?? [:]).filter { _, row in
            (try? JSONSerialization.data(withJSONObject: row)).map { String(decoding: $0, as: UTF8.self).contains(#""change":"cursor""#) } == true
        }.keys.sorted()
        #expect(ids.count >= 9)
        for id in ids {
            let before = all.app.cursorPlays.count
            try await all.play(id)
            #expect(await all.app.until { !all.moments.running.isEmpty }, "\(id) never came. \(all.app.notes)")
            // This one waits for a second hand.
            if id == "high-five" {
                #expect(await all.app.until(15) { all.stage.live.first?.ready == true })
                try await Task.sleep(for: .milliseconds(600))
                for name in ["Ada", "Juno"] { _ = try await all.service.ask(["op": "moment:told", "event": ["on": "shake", "name": name]]) }
            }
            #expect(await all.app.until(8) { all.app.cursorPlays.count > before }, "\(id) moved nothing. \(all.app.notes)")
            let moved = all.app.cursorPlays.dropFirst(before)
            print("MEASURED \(id): \(moved)")
            // One that is about somebody else leaves the person's alone.
            let isAboutThem = moved.contains { $0.hasPrefix("me ") }
            #expect((all.cursors.yours == "me" && all.cursors.you != nil) == isAboutThem, "\(id)")
            _ = await all.escapes(id)
        }
    }

    @Test func aPictureAndASoundOfTheirOwn() async throws {
        let all = try await Together()
        defer { all.end() }
        let folder = all.service.home
        let bits = try #require(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 200, pixelsHigh: 200, bitsPerSample: 8, samplesPerPixel: 4,
                                                 hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        for at in 0..<40_000 { bits.setColor(NSColor(deviceRed: 1, green: 0, blue: 1, alpha: 1), atX: at % 200, y: at / 200) }
        let (dog, bark) = (folder.appendingPathComponent("My dog.png"), folder.appendingPathComponent("My bark.wav"))
        try #require(bits.representation(using: .png, properties: [:])).write(to: dog)
        try wave(seconds: 1).write(to: bark)

        let host = all.moments.host
        let picture = try await host.keep(.file(dog)), sound = try await host.keep(.file(bark))
        #expect(picture.value == .words("picture:my-dog") && picture.name == "My dog" && sound.value == .words("sound:my-bark"))
        #expect(all.moments.app.tables?.still("picture", "picture:my-dog") != nil, "the maker can show it at once")

        var row = try await all.moments.keeper.moment("cha-ching").value
        row = try await host.put(row, "do.1.play", picture.value)
        row = try await host.put(row, "do.0.play", sound.value)
        host.play(row, .now)
        #expect(try await falls { try await all.look("own-picture") }, "their picture isn't on the screen")
        #expect(all.app.sounds.held.values.contains { $0.file.hasSuffix(".wav") && $0.file.count > 20 }, "their sound isn't heard: \(all.app.sounds.held.values.map(\.file))")
        _ = await all.escapes("own")

        // Kept, and the app starts again: the card shows it, still and alive, before anything was played.
        let kept = try await host.keep(.moment(row))
        try await all.restart()
        #expect(await all.app.until { all.moments.app.tables?.still("picture", "picture:my-dog") != nil })
        let window = MomentPanel(frame: CGRect(origin: MomentsOnTheRealPageTests.nowhere().origin, size: CGSize(width: 516, height: 322)))
        defer { window.close() }
        window.contentView = NSHostingView(rootView: all.moments.host.view(.init(kind: "moment", value: kept.value, alive: true, size: .desktop)))
        window.orderFrontRegardless()
        #expect(await all.app.until(15) { all.stage.picturePage?.webView.alphaValue == 1 })
        let card = try #require(all.stage.picturePage).webView
        #expect(try await falls { try await MomentsOnTheRealPageTests.shot(card, as: "own-picture-in-the-card") }, "their picture isn't in the card")
    }

    @Test func aModeAndAGameStayUntilTheyAreStopped() async throws {
        let all = try await Together()
        defer { all.end() }
        for id in ["disco-time", "night-mode", "keep-it-up", "window-snake"] {
            try await all.play(id)
            #expect(await all.app.until { !all.moments.running.isEmpty }, "\(id) never came. \(all.app.notes)")
            let bits = try await all.look("stays-\(id)", after: 2_500)
            print("MEASURED \(id): \(MomentsOnTheRealPageTests.colours(bits).count) colours, stays: \(all.moments.running.map(\.stays))")
            #expect(all.stage.playing && MomentsOnTheRealPageTests.colours(bits).count > 5, "\(id) is gone or shows nothing")
            _ = await all.escapes(id)
        }
    }

    /// Nobody presses anything: the service says what is awaited, the app looks, and the moment comes and goes.
    @Test func whatTheAppSeesSetsAMomentOff() async throws {
        let all = try await Together()
        defer { all.end() }
        func make(_ id: String, when: [String: Any], does: [String: Any], ends: [[String: Any]] = []) async throws {
            let row: [String: Any] = ["id": id, "name": id, "words": "Something happens.", "when": [when], "do": [does], "ends": ends]
            _ = try await all.service.ask(["op": "moments_make", "row": row])
        }
        func runs(_ id: String) async -> Bool { await all.app.until(10) { all.moments.running.contains { $0.row["id"] == .words(id) } } }
        try await make("nap", when: ["on": "idle", "if": ["minutes": 5]], does: ["play": "picture:💤", "for": "stay"], ends: [["on": "back"]])
        #expect(await all.app.until { all.moments.senses.awaited.contains("idle") && all.moments.senses.isListening.clock }, "the app never heard that it is awaited")
        all.app.untouched = 4 * 60 + 58
        all.moments.senses.look()
        all.app.untouched = 5 * 60 + 1
        all.moments.senses.look()
        #expect(await runs("nap"), "nobody was here for five minutes. \(all.app.notes)")
        #expect(MomentsOnTheRealPageTests.colours(try await all.look("nobody-is-here")).count > 2)
        #expect(await all.app.until { all.moments.senses.awaited.contains("back") }, "it waits for them now")
        all.app.untouched = 0
        all.moments.senses.look()
        #expect(await all.app.until(10) { all.moments.running.isEmpty }, "they are back, so it goes")

        try await make("woohoo", when: ["on": "typed", "if": ["words": "woohoo"]], does: ["play": "picture:🎉", "for": 20_000])
        #expect(await all.app.until { all.moments.senses.awaited.contains("typed") })
        #expect(!(await all.moments.takes(typed: "What is the time?")), "that is for an AI")
        #expect(await all.moments.takes(typed: "Woohoo!"))
        #expect(await runs("woohoo"))
    }

    /// Their picture falls in from above after the coins, sooner on a quick Mac than on a busy one. So it is looked for, not waited for.
    private func falls(_ look: () async throws -> NSBitmapImageRep) async throws -> Bool {
        let began = Date()
        while began.timeIntervalSinceNow > -8 {
            if isMagenta(try await look()) { print("MEASURED their own picture is there after \(-began.timeIntervalSinceNow) s"); return true }
            try await Task.sleep(for: .milliseconds(200))
        }
        return false
    }

    private func isMagenta(_ bits: NSBitmapImageRep) -> Bool {
        (0..<40_000).contains { at in
            guard let colour = bits.colorAt(x: bits.pixelsWide * (at % 200) / 200, y: bits.pixelsHigh * (at / 200) / 200)?.usingColorSpace(.deviceRGB) else { return false }
            return colour.alphaComponent > 0.8 && colour.redComponent > 0.75 && colour.blueComponent > 0.75 && colour.greenComponent < 0.35
        }
    }

    /// A tone as a WAV file.
    private func wave(seconds: Double) -> Data {
        let samples = (0..<Int(seconds * 22_050)).map { Int16(8_000 * sin(Double($0) * 2 * .pi * 440 / 22_050)) }
        func bytes<Number: FixedWidthInteger>(_ number: Number) -> Data { withUnsafeBytes(of: number.littleEndian) { Data($0) } }
        let sound = samples.reduce(into: Data()) { $0.append(bytes($1)) }
        let parts: [Data] = [Data("RIFF".utf8), bytes(UInt32(36 + sound.count)), Data("WAVEfmt ".utf8), bytes(UInt32(16)), bytes(UInt16(1)), bytes(UInt16(1)),
                             bytes(UInt32(22_050)), bytes(UInt32(44_100)), bytes(UInt16(2)), bytes(UInt16(16)), Data("data".utf8), bytes(UInt32(sound.count)), sound]
        return Data(parts.joined())
    }
}

@Suite(.enabled(if: RealService.program != nil)) @MainActor struct MomentsAfterACallTests {
    @Test func whatWaitedDuringACallIsOneRowBehindTheBell() async throws {
        let all = try await Together()
        defer { all.end() }
        for id in ["money-dance", "first-framed"] { _ = try await all.service.ask(["op": "moments_change", "id": id, "on": true]) }
        all.app.busy.set("call", true)
        try await Task.sleep(for: .milliseconds(200))
        let sale: [String: Any] = ["on": "sale", "name": "Juno", "amount": 125, "shown": "$125", "what": "a hoodie"]
        _ = try await all.service.ask(["op": "moment:told", "event": sale])
        // One of the two gathers for three seconds first.
        try await Task.sleep(for: .milliseconds(3_600))
        #expect(all.moments.running.isEmpty && all.app.listed.isEmpty, "nothing during a call")
        all.app.busy.set("call", false)
        // The service waits half a minute after a call.
        #expect(await all.app.until(40) { !all.app.listed.isEmpty })
        #expect(all.app.listed == ["While you were busy | First one, framed and Money dance. | -"])
        #expect(await all.app.until { all.stage.live.first?.ready == true }, "the sentence is on the screen too")
        try await Task.sleep(for: .milliseconds(800))
        #expect(MomentsOnTheRealPageTests.colours(try await MomentsOnTheRealPageTests.shot(try #require(all.stage.live.first).webView, as: "after-a-call")).count > 5)
    }
}

/// What a person sees, with what the real service says. The windows are never shown.
@Suite(.serialized, .enabled(if: RealService.program != nil)) @MainActor struct MomentPicturesTests {
    @Test(arguments: ["light", "dark"]) func everyStateHasAPicture(_ scheme: String) async throws {
        let service = try await RealService()
        let before = NSApplication.shared.appearance, appearance = try #require(NSAppearance(named: scheme == "dark" ? .darkAqua : .aqua))
        NSApplication.shared.appearance = appearance
        defer {
            NSApplication.shared.appearance = before
            service.stop()
        }
        func window(_ name: String, width: CGFloat? = nil, most: CGFloat = 900) async throws -> (NSWindow, AppState) {
            let state = try serviceSample()
            let window = MomentShots.window(name, state: state, appearance: appearance, width: width, most: most) { try await service.ask($0) }
            try await settle(window, name == "moments-card" ? 40 : 14)
            window.setContentSize(window.contentView?.fittingSize ?? window.frame.size)
            try await settle(window, 8)
            return (window, state)
        }
        for name in ["moments-menu", "moments-maker", "moments-found", "moments-running", "moments-card"] {
            let (window, state) = try await window(name)
            try draw(window, as: "\(name)-\(scheme)")
            #expect(name == "moments-menu" || state.moments.madeMaker?.groups.contains { !$0.items.isEmpty } == true, "\(name) is empty")
            if name == "moments-found" { #expect(window.frame.height < 400, "nearly empty") }
            state.moments.makerOpen = false
        }
        // The narrowest menu on a low screen: all of it fits.
        for name in ["moments-maker", "moments-card"] {
            let (window, state) = try await window(name, width: 480, most: 620)
            #expect(window.frame.width == 480 + 48 && window.frame.height <= 620 + 48)
            try draw(window, as: "\(name)-small-\(scheme)")
            state.moments.makerOpen = false
        }
        let settings = hidden(SettingsView(state: try serviceSample(), initialPane: .general), size: CGSize(width: SettingsMetrics.windowWidth, height: 3_600))
        settings.appearance = appearance
        try await settle(settings, 10)
        try draw(settings, as: "moments-settings-\(scheme)")
        try await wheel(service, scheme, appearance)
        try await bell(scheme, appearance)
    }

    /// The pointer is on the third of the favourites.
    private func wheel(_ service: RealService, _ scheme: String, _ appearance: NSAppearance) async throws {
        let app = MadeUpApp()
        defer { app.forget() }
        app.answer = { try await service.ask($0) }
        let (moments, stage) = try MomentsOnTheRealPageTests.real(app, own: service.files)
        defer { stage.shutDown() }
        moments.hear("moments:changed", [:])
        #expect(await app.until { moments.loved.count == 8 })
        moments.openWheel()
        moments.wheel.model?.move(to: CGSize(width: 130, height: 0))
        let panel = try #require(moments.wheel.panel)
        panel.appearance = appearance
        panel.backgroundColor = scheme == "dark" ? NSColor(white: 0.12, alpha: 1) : NSColor(red: 0.957, green: 0.941, blue: 0.91, alpha: 1)
        try await settle(panel, 14)
        try draw(panel, as: "moments-wheel-\(scheme)")
        moments.wheel.close()
    }

    /// An AI, a person, and what waited.
    private func bell(_ scheme: String, _ appearance: NSAppearance) async throws {
        let feed = NoticeFeed()
        feed.momentSaid("Cha-ching", "Juno bought something. $25.", about: "cha-ching")
        feed.momentSaid("While you were busy", "First one, framed and Money dance.", about: nil)
        feed.personSaid(id: "person:sam", name: "Sam", provider: nil, text: "Can you look at the drop notes?")
        feed.aisAtWork([AIAtWork(id: "atlas", title: "Plan the launch week", provider: "claude", state: "working", say: "Running tests")])
        let list = NoticeCenterView(center: feed.center, faces: .xdive, onAction: { _, _, _ in }).environment(\.livingFaceStill, true)
            .frame(width: 340, height: 420).padding(12)
        let window = hidden(list, size: CGSize(width: 364, height: 444))
        window.appearance = appearance
        try await settle(window, 8)
        try draw(window, as: "moments-bell-\(scheme)")
    }

    /// With the window's own ground, and in its own light or dark.
    private func draw(_ window: NSWindow, as name: String) throws {
        let view = try #require(window.contentView?.superview ?? window.contentView)
        #expect(!window.isVisible)
        let bits = try #require(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: Int(view.bounds.width * 2), pixelsHigh: Int(view.bounds.height * 2), bitsPerSample: 8,
            samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        bits.size = view.bounds.size
        view.layoutSubtreeIfNeeded()
        window.effectiveAppearance.performAsCurrentDrawingAppearance { view.cacheDisplay(in: view.bounds, to: bits) }
        try MomentsOnTheRealPageTests.keep(bits, as: name)
    }
}
