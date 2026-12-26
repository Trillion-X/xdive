import AppKit
import CoreVideo
import ScreenLookMacChrome
import SwiftUI
import Testing
@testable import XdiveApp
@testable import XdiveClient
import XdiveCore

/// You step back from your screen, see everybody, go to somebody, and are home again. No window opens and nothing real is captured.
@MainActor @Suite(.serialized) struct StepBackRoomTests {
    @MainActor final class Day {
        let state: AppState
        let desktops: SurfaceViewerController
        let mac = PretendMac()
        let step: StepBack
        let screens: OwnScreens
        /// What the AIs were told.
        private(set) var told: [String] = []
        /// How often a screen of yours was asked for, and which pictures still run.
        private(set) var asked: [(id: CGDirectDisplayID, edge: Int)] = []
        private(set) var running = 0
        /// Your screen's first picture, where it `isLate`.
        private(set) var picture: (() -> Void)?
        var pointer = CGPoint(x: 900, y: 500)
        private let store: UserDefaults
        private let suite = "ai.xdive.step-back.\(UUID().uuidString)"

        init(_ names: [String], screens frames: [CGRect] = [CGRect(x: 0, y: 0, width: 1728, height: 1117)], picture: CVPixelBuffer? = Day.screen(864, 558), isLate: Bool = false, mayLook: Bool = true,
             waits: Double = 0.15, haveDesktops: Bool = true) {
            _ = NSApplication.shared
            store = UserDefaults(suiteName: suite)!
            state = AppState(store: store)
            state.actors = names.map { ActorSeen(id: "present:\($0)", name: $0, voice: nil, working_on: "Answering Acme", speaking: false, provider: "claude", on_call: true, lifecycle: "active") }
            state.overlay.opensWindows = false
            desktops = SurfaceViewerController(appState: state, surfaceHub: ActorSurfaceStreamHub(desktops: AIDesktops.pretend(mac), captureBackend: mac))
            desktops.showsOnlyFriends = !haveDesktops
            var me: () -> Day? = { nil }
            screens = OwnScreens { id, care, show in
                await MainActor.run {
                    me()?.asked.append((id, care.edge))
                    guard mayLook else { return nil }
                    me()?.running += 1
                    if let picture { if isLate { me()?.picture = { show(picture) } } else { show(picture) } }
                    return ActorSurfaceStreamToken { Task { @MainActor in me()?.running -= 1 } }
                }
            }
            var look: StepBackLook = MacLook.current.rows()
            (look.keys.settles, look.keys.peeks, look.waits) = (0.05, 0.2, waits)
            mac.standing = [Self.notes, Self.mail]
            step = StepBack(window: nil, desktops: desktops, overlay: state.overlay, handOver: haveDesktops ? HandOver(viewer: desktops, places: mac, shelf: false) : nil, screens: screens,
                            places: mac, mover: mac, mine: { frames.enumerated().map { OwnScreen(id: CGDirectDisplayID($0.offset + 1), frame: $0.element) } },
                            pointer: { me()?.pointer ?? .zero }, look: look, store: store)
            me = { [weak self] in self }
            state.controlSocketSend = { _, payload, _ in
                if payload["op"] as? String == "actor_steer", let text = payload["text"] as? String { DispatchQueue.main.async { me()?.told.append(text) } }
                return ["ok": true]
            }
        }
        deinit { store.removePersistentDomain(forName: suite) }

        /// The two windows on the picture below, front to back.
        nonisolated static let notes = PlacedWindow(windowID: 3, pid: 999_903, appName: "Notes", title: "", frame: CGRect(x: 760, y: 402, width: 795, height: 648))
        nonisolated static let mail = PlacedWindow(windowID: 2, pid: 999_902, appName: "Mail", title: "Inbox", frame: CGRect(x: 104, y: 201, width: 864, height: 782))
        var now: RoomNow { RoomNow(step, in: CGSize(width: 1728, height: 1117)) }
        /// Where in the room a spot of your own screen is.
        func spot(_ x: Double, _ y: Double) -> CGPoint { RoomCamera(on: screens.all[0].frame, within: now.mine[0].place).sees(CGRect(x: x, y: y, width: 0, height: 0)).origin }
        func whereabouts(_ window: PlacedWindow) -> CGRect? { mac.standing.first { $0.windowID == window.windowID }?.frame }

        /// Until it is so. The camera flies on the app's own clock.
        func until(_ what: String, _ isSo: () -> Bool) async {
            for _ in 0 ..< 600 where !isSo() { try? await Task.sleep(for: .milliseconds(5)) }
            #expect(isSo(), "\(what)")
        }
        func open(_ names: [String]) async {
            for name in names { _ = desktops.newDesktop(name: name, owner: state.actors.first { $0.name == name }) }
            await until("the desktops are there") { desktops.desktops.count == names.count }
        }
        var room: Bool { step.place == .room && step.hasArrived }
        var isHome: Bool { step.place == .home && !step.isOpen && screens.all.isEmpty }

        /// A screen with something on every part of it, so a wrong place shows.
        nonisolated static func screen(_ width: Int, _ height: Int) -> CVPixelBuffer {
            var made: CVPixelBuffer?
            CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32BGRA, [kCVPixelBufferIOSurfacePropertiesKey: [:], kCVPixelBufferCGBitmapContextCompatibilityKey: true] as CFDictionary, &made)
            let buffer = made!
            CVPixelBufferLockBaseAddress(buffer, [])
            defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
            let context = CGContext(data: CVPixelBufferGetBaseAddress(buffer), width: width, height: height, bitsPerComponent: 8, bytesPerRow: CVPixelBufferGetBytesPerRow(buffer),
                                    space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)!
            let ground = CGGradient(colorsSpace: nil, colors: [CGColor(red: 0.16, green: 0.3, blue: 0.72, alpha: 1), CGColor(red: 0.85, green: 0.45, blue: 0.4, alpha: 1)] as CFArray, locations: nil)!
            context.drawLinearGradient(ground, start: .zero, end: CGPoint(x: width, y: height), options: [])
            for (x, y, w, h, white) in [(0.06, 0.12, 0.5, 0.7, 1.0), (0.44, 0.06, 0.46, 0.58, 0.13)] {
                let frame = CGRect(x: x * Double(width), y: y * Double(height), width: w * Double(width), height: h * Double(height))
                context.setFillColor(CGColor(gray: white, alpha: 1))
                context.fill(frame)
                for line in 0 ..< 9 {
                    context.setFillColor(CGColor(gray: white > 0.5 ? 0.25 : 0.8, alpha: line == 0 ? 0.95 : 0.4))
                    context.fill(CGRect(x: frame.minX + 20, y: frame.maxY - 34 - Double(line) * 24, width: frame.width * [0.3, 0.8, 0.7, 0.76, 0.5, 0.82, 0.66, 0.74, 0.4][line], height: line == 0 ? 11 : 6))
                }
            }
            context.setFillColor(CGColor(gray: 0.96, alpha: 1))
            context.fill(CGRect(x: 0, y: height - 14, width: width, height: 14))
            return buffer
        }
    }

    // MARK: The keys

    @Test func holdingShowsEverybodyAndLettingGoBringsYouHome() async {
        let day = Day(["Nova", "Kai"])
        await day.open(["Nova"])
        day.step.keysDown()
        #expect(!day.step.isOpen, "it isn't clear yet that you mean this")
        await day.until("you are in the room") { day.room }
        #expect(day.state.overlay.away == CGRect(x: 0, y: 0, width: 1728, height: 1117), "the cursors are on the picture now")
        await day.until("everybody's pictures are live") { day.mac.running == 1 && day.running == 1 }
        #expect(day.desktops.wallTiles().map(\.title) == ["Nova"] && day.desktops.quietActors().map(\.name) == ["Kai"])
        try? await Task.sleep(for: .milliseconds(200)) // Longer than a short press, however quickly the pictures came.
        day.step.keysUp()
        await day.until("you are home") { day.isHome }
        #expect(day.state.overlay.away == nil && !day.desktops.isVisible)
        await day.until("nothing is looked at any more") { day.mac.running == 0 && day.running == 0 }
    }

    /// A tour opens the room for a moment, to show it. That isn't their own visit, also not once it has flown home: then it is their turn.
    /// When they hold the keys before that, they are there themselves.
    @Test func whatATourShowsYouIsNotYourOwnVisit() async {
        let day = Day(["Nova"]), keys: NSEvent.ModifierFlags = [.control, .option, .command]
        var held: NSEvent.ModifierFlags = .capsLock
        let tour = TourInApp(state: day.state, icon: { nil }, click: {}, popover: { nil }, room: { day.step }, held: { held }) {}
        /// How often they have been in the room themselves, once this is so.
        func visits(once what: String, _ isSo: () -> Bool) async -> TourFact? {
            await day.until(what, isSo)
            return tour.facts["was_in_the_room"]
        }
        tour.begins()
        tour.visit(true)
        let shown = await visits(once: "the tour shows you the room") { day.room }
        tour.visit(false)
        #expect(shown == .number(0) && tour.isVisit, "it stays the tour's until the room has closed")
        let after = await visits(once: "you are home again") { day.isHome }
        #expect(after == .number(0) && !tour.isVisit, "now it is your turn")
        held = keys
        day.step.keysDown()
        _ = await visits(once: "you are in the room") { day.room }
        try? await Task.sleep(for: .milliseconds(200)) // Longer than a short press.
        held = []
        day.step.keysUp()
        let yours = await visits(once: "you are home") { day.isHome }
        #expect(yours == .number(1))
        tour.begins()
        tour.visit(true)
        _ = await visits(once: "the tour shows it once more") { day.room }
        held = keys
        #expect(tour.facts["was_in_the_room"] == .number(0) && !tour.isVisit, "you have taken over")
        day.step.goHome()
        let both = await visits(once: "you are home from there") { day.isHome }
        #expect(both == .number(1))
    }

    /// A busy Mac is so late that you go home before the camera has left your screen. Then it doesn't leave any more.
    @Test func whoGoesHomeBeforeTheCameraLeavesIsHome() async throws {
        let day = Day(["Nova"])
        var arrives: [() -> Void] = []
        day.step.flies = { _, moves, arrived in
            moves()
            arrives.append(arrived)
        }
        day.step.open()
        let here = try #require(day.screens.all.first), appears = here.onSeen
        here.onSeen = {
            appears?()
            #expect(day.step.isShown && day.step.place == .home, "its picture lies over your screen, and nothing moves yet")
            day.step.goHome()
        }
        await day.until("it flies home") { !arrives.isEmpty }
        try? await Task.sleep(for: .milliseconds(100))
        #expect(day.step.place == .home && arrives.count == 1, "it doesn't leave after that")
        arrives.forEach { $0() }
        await day.until("you are home") { day.isHome }
    }

    /// An empty screen over yours would look broken. So a busy Mac has time for the picture, and the tour's keys stay lit until it is there.
    @Test func theRoomOpensWithThePictureOfYourScreen() async {
        let day = Day(["Nova"], isLate: true, waits: 60), tour = TourInApp(state: day.state, icon: { nil }, click: {}, popover: { nil }, room: { day.step }, held: { [] }) {}
        tour.begins()
        tour.visit(true)
        await day.until("the picture was asked for") { day.picture != nil }
        try? await Task.sleep(for: .milliseconds(50))
        #expect(day.step.isOpen && !day.step.isShown && day.state.overlay.away == nil && tour.isVisit && !tour.isRoomThere && !tour.isCovered)
        day.picture?()
        await day.until("you are in the room") { day.room }
        #expect(tour.isVisit && tour.isRoomThere && tour.isCovered)
        tour.visit(false)
        await day.until("you are home") { day.isHome }
        #expect(tour.facts["was_in_the_room"] == .number(0) && !tour.isVisit)
        // Who goes home before it is there hasn't been in it.
        day.step.open()
        #expect(tour.facts["was_in_the_room"] == .number(0) && day.step.isOpen && !day.step.isShown)
        day.step.goHome()
        #expect(tour.facts["was_in_the_room"] == .number(0) && !day.step.isOpen)
        await day.until("you are home") { day.isHome }
    }

    @Test func whereNobodyMayLookTheRoomOpensAtOnce() async {
        let day = Day([], mayLook: false, waits: 60)
        day.step.open()
        await day.until("you are in the room") { day.room }
        day.step.goHome()
        await day.until("you are home") { day.isHome }
        // Whoever holds the keys is asked for a moment whether they mean it, and by then it is clear that no picture comes.
        day.step.keysDown()
        await day.until("you are in the room again") { day.room }
        day.step.goHome()
        await day.until("you are home again") { day.isHome }
    }

    @Test func aShortPressStaysUntilYouPressAgain() async {
        let day = Day(["Nova"])
        day.step.keysDown()
        day.step.keysUp()
        await day.until("you are in the room") { day.room }
        try? await Task.sleep(for: .milliseconds(300))
        #expect(day.room, "and stay there")
        day.step.keysDown()
        day.step.keysUp()
        await day.until("you are home") { day.isHome }
    }

    @Test func aShortcutOfAnotherProgramShowsNothing() async {
        let day = Day(["Nova"])
        day.step.keysDown()
        day.step.keysWereNotForThis()
        day.step.keysUp()
        try? await Task.sleep(for: .milliseconds(200))
        #expect(day.isHome && day.state.overlay.away == nil)
        await day.until("nothing is looked at any more") { day.running == 0 }
    }

    @Test func lettingGoOverSomebodyTakesYouThere() async throws {
        let day = Day(["Nova", "Kai"])
        await day.open(["Nova"])
        day.step.keysDown()
        await day.until("you are in the room") { day.room }
        let nova = try #require(day.desktops.wallTiles().first?.id)
        day.step.under = .picture(nova)  // it came to lie under your pointer, and you didn't go there
        try await Task.sleep(for: .milliseconds(200))
        day.step.keysUp()
        await day.until("you are home") { day.isHome }

        day.step.keysDown()
        await day.until("you are in the room") { day.room }
        day.pointer.x += 200
        day.step.under = .picture(nova)
        day.step.keysUp()
        #expect(day.step.place == .with(nova))
        await day.until("you are there") { day.step.hasArrived && day.mac.asked.last?.edge == PictureCare.open.edge }
        day.step.keysDown()
        await day.until("the keys bring you home from there too") { day.isHome }
    }

    // MARK: Going around

    @Test func theEmptyRoomButtonTakesMeHome() async throws {
        let day = Day([])
        day.step.open()
        await day.until("you are in the room") { day.room }
        try await withAScreenReader {
            let window = hidden(RoomView(day.step), size: CGSize(width: 1024, height: 720))
            try await settle(window)
            try press("Back to my screen", in: window.contentView)
            await day.until("you are home") { day.isHome }
        }
    }

    @Test func escapeIsOneStepBack() async throws {
        let day = Day(["Nova", "Kai"])
        await day.open(["Nova", "Kai"])
        day.step.open()
        #expect(day.step.showsKeys, "you came by a button, so it shows the keys")
        await day.until("you are in the room") { day.room }
        func key(_ code: UInt16, _ letters: String = "") -> Bool {
            day.step.take(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil, characters: letters, charactersIgnoringModifiers: letters, isARepeat: false, keyCode: code)!)
        }
        // Type, and only who matches is there.
        #expect(key(40, "k") && key(0, "a") && day.desktops.query == "ka" && day.desktops.wallTiles().map(\.title) == ["Kai"])
        #expect(key(51) && day.desktops.query == "k")
        #expect(key(36, "\r") && day.step.place == .with(day.desktops.wallTiles()[0].id), "Return goes to the first one")
        await day.until("you are there") { day.step.hasArrived }

        let kai = try #require(day.desktops.openTile())
        day.step.touch(.mouseMove, at: CGPoint(x: 0.5, y: 0.5), .init(), on: kai)
        #expect(!day.desktops.steppedIn, "looking takes nothing from anybody")
        day.step.touch(.mouseDown, at: CGPoint(x: 0.5, y: 0.5), .init(), on: kai)
        #expect(day.desktops.steppedIn && !key(53), "with the hands in there Escape is for the AI's desktop")
        day.step.back()
        #expect(day.step.place == .room && !day.desktops.steppedIn, "it has its hands back")
        await day.until("you are in the room") { day.room }
        #expect(key(53) && day.desktops.query.isEmpty && day.step.place == .room, "first what you typed goes")
        #expect(key(53) && day.step.place == .home)
        await day.until("then you are home") { day.isHome }
    }

    @Test func withoutAPictureOfYourScreenTheRoomStillOpens() async {
        let day = Day([], picture: nil)
        day.step.open()
        await day.until("it waits a moment, not for ever") { day.room }
        day.step.goHome()
        await day.until("you are home") { day.isHome }
    }

    @Test func theScreenYourPointerIsOnComesFirstAndSharpest() async {
        let day = Day([], screens: [CGRect(x: 0, y: 0, width: 1728, height: 1117), CGRect(x: 1728, y: -200, width: 2560, height: 1440)])
        day.pointer = CGPoint(x: 2000, y: 100)
        day.step.open()
        await day.until("you are in the room") { day.room && day.asked.count == 2 }
        #expect(day.screens.all.map(\.id) == [2, 1] && day.state.overlay.away?.minX == 1728)
        #expect(Dictionary(uniqueKeysWithValues: day.asked.map { ($0.id, $0.edge) }) == [2: day.step.look.pictures.near.edge, 1: day.step.look.pictures.far.edge])
        day.step.goHome()
        await day.until("you are home") { day.isHome }
    }

    @Test func aClickWithTheKeysDownIsAClick() throws {
        let held = try #require(NSEvent.mouseEvent(with: .leftMouseDown, location: CGPoint(x: 5, y: 6), modifierFlags: [.control, .option, .command, .capsLock], timestamp: 1, windowNumber: 0, context: nil, eventNumber: 3, clickCount: 1, pressure: 1))
        let click = StepBackPanel.plain(held)
        #expect(click.modifierFlags.isDisjoint(with: [.control, .option, .command]) && click.locationInWindow == held.locationInWindow && click.clickCount == 1)
        let right = try #require(NSEvent.mouseEvent(with: .leftMouseDown, location: .zero, modifierFlags: .control, timestamp: 1, windowNumber: 0, context: nil, eventNumber: 3, clickCount: 1, pressure: 1))
        #expect(StepBackPanel.plain(right) === right, "⌃ alone is still a right click")
    }

    // MARK: A window in your hand

    @Test func aWindowYouLetGoOnSomebodyGoesToThemAndComesBackTheSameWay() async throws {
        let day = Day(["Nova", "Kai"])
        await day.open(["Nova"])
        day.step.open()
        await day.until("you are in the room") { day.room && day.desktops.wallTiles().first?.frameImage != nil }
        let nova = try #require(day.now.others.first), desktop = try #require(nova.tile.desktop?.id), start = day.spot(300, 230)

        day.step.point(at: start, in: day.now)
        #expect(day.step.over?.window == Day.mail, "what you can take is marked")
        day.step.pull(from: start, to: CGPoint(x: start.x + 60, y: start.y), in: day.now)
        let held = try #require(day.step.held)
        #expect(held.stands.window == Day.mail && held.picture != nil && day.step.landing == nil && day.step.over == nil)
        let small = held.frame(0.5), grip = CGPoint(x: (start.x - held.stands.place.minX) / held.stands.place.width, y: (start.y - held.stands.place.minY) / held.stands.place.height)
        #expect(abs(small.minX + small.width * grip.x - start.x - 60) < 0.01 && abs(small.minY + small.height * grip.y - start.y) < 0.01, "you hold it where you took it, whatever its size")

        day.step.pull(from: start, to: CGPoint(x: nova.place.midX, y: nova.place.midY), in: day.now)
        #expect(day.step.landing == .somebody(.desktop(desktop)))
        day.step.keysUp()
        #expect(day.step.place == .room, "with your hand full, letting go of the keys changes nothing")
        day.step.letGo(in: day.now)
        await day.until("it is on Nova's desktop") { day.whereabouts(Day.mail).map { $0.midX < 0 } == true && day.step.held == nil }
        await day.until("Nova is told") { day.told.contains { $0.contains("Mail") } }
        #expect(day.whereabouts(Day.notes) == Day.notes.frame && day.step.place == .room)

        // Out of the AI's desktop, onto your own screen.
        await day.until("the hand-over is done") { day.desktops.handOverWords.isEmpty }
        let there = CGPoint(x: nova.place.midX, y: nova.place.midY)
        day.step.pull(from: there, to: day.spot(900, 100), in: day.now)
        #expect(day.step.held?.stands.desktop == desktop && day.step.landing == .mine)
        day.step.letGo(in: day.now)
        await day.until("it stands where it stood") { day.whereabouts(Day.mail) == Day.mail.frame && day.step.held == nil }
        day.step.goHome()
        await day.until("you are home") { day.isHome }
    }

    @Test func aWindowLetGoOnAFaceGivesThatAIADesktop() async throws {
        let day = Day(["Kai"])
        day.step.open()
        await day.until("you are in the room") { day.room }
        let kai = try #require(day.now.faces.first), face = CGRect(x: 800, y: 1000, width: 60, height: 60)
        day.step.faces[kai.id] = face
        day.step.pull(from: day.spot(1000, 420), to: CGPoint(x: face.midX, y: face.midY), in: day.now)
        #expect(day.step.held?.stands.window == Day.notes && day.step.landing == .somebody(.actor(kai.id)))
        day.step.letGo(in: day.now)
        await day.until("Kai has a desktop with it") { day.desktops.desktops.count == 1 && day.whereabouts(Day.notes).map { $0.midX < 0 } == true }
        day.step.goHome()
        await day.until("you are home") { day.isHome }
    }

    /// Not every version gives AIs desktops. The room is there all the same.
    @Test func withoutDesktopsEverybodyHasAFace() async {
        let day = Day(["Nova", "Kai"], haveDesktops: false)
        day.step.open()
        await day.until("you are in the room") { day.room }
        #expect(day.now.others.isEmpty && Set(day.now.faces.map(\.name)) == ["Nova", "Kai"] && day.mac.running == 0)
        let start = day.spot(300, 230)
        day.step.point(at: start, in: day.now)
        #expect(day.step.over?.window == Day.mail, "you can go home to it")
        day.step.pull(from: start, to: CGPoint(x: start.x + 60, y: start.y), in: day.now)
        #expect(day.step.held == nil, "nobody has a place to put it")
        day.step.goHome()
        await day.until("you are home") { day.isHome }
        #expect(day.desktops.quietActors().isEmpty, "the wall is only about friends")
    }

    @Test func lettingGoAnywhereElseChangesNothing() async throws {
        let day = Day(["Nova"])
        await day.open(["Nova"])
        day.step.open()
        await day.until("you are in the room") { day.room }
        day.step.pull(from: day.spot(1700, 60), to: CGPoint(x: 900, y: 900), in: day.now)
        #expect(day.step.held == nil, "no window stands there")
        day.step.letGo(in: day.now)

        let start = day.spot(300, 230)
        day.step.pull(from: start, to: CGPoint(x: 860, y: 40), in: day.now)
        #expect(day.step.held != nil && day.step.landing == nil)
        day.step.letGo(in: day.now)
        await day.until("it went back") { day.step.held == nil }

        day.step.pull(from: start, to: CGPoint(x: 860, y: 40), in: day.now)
        day.step.back()
        await day.until("Escape puts it back too") { day.step.held == nil }
        day.step.pull(from: start, to: CGPoint(x: 870, y: 40), in: day.now)
        #expect(day.step.held == nil && day.step.place == .room, "and it stays there until you take it again")
        #expect(day.whereabouts(Day.mail) == Day.mail.frame && day.told.isEmpty)
        day.step.goHome()
        await day.until("you are home") { day.isHome }
    }

    /// The same with a real pointer: a press goes to somebody, a pull takes the window along.
    @Test func aPressIsAPressAndAPullIsAPull() async throws {
        let day = Day(["Nova"])
        await day.open(["Nova"])
        day.step.open()
        await day.until("you are in the room") { day.room && day.desktops.wallTiles().first?.frameImage != nil }
        // Far beside every screen: a view only takes presses in a window that is there.
        let window = NSWindow(contentRect: NSRect(x: -9000, y: -9000, width: 1728, height: 1117), styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: RoomView(day.step).environment(\.livingAvatarStatic, true))
        window.orderFrontRegardless()
        defer { window.close() }
        pass(0.2)
        func pointer(_ kind: NSEvent.EventType, _ at: CGPoint) throws {
            window.sendEvent(try #require(NSEvent.mouseEvent(with: kind, location: CGPoint(x: at.x, y: 1117 - at.y), modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                             windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: kind == .leftMouseUp ? 0 : 1)))
            pass(0.02)
        }
        let nova = try #require(day.now.others.first?.place), start = day.spot(300, 230), there = CGPoint(x: nova.midX, y: nova.midY)
        try pointer(.leftMouseDown, start)
        for part in stride(from: 0.1, through: 1, by: 0.1) { try pointer(.leftMouseDragged, CGPoint(x: start.x + (there.x - start.x) * part, y: start.y + (there.y - start.y) * part)) }
        #expect(day.step.held?.stands.window == Day.mail)
        #expect(day.step.landing != nil)
        try pointer(.leftMouseUp, there)
        await day.until("the window is on Nova's desktop") { day.whereabouts(Day.mail).map { $0.midX < 0 } == true }
        pass(1)
        #expect(day.step.held == nil && day.step.place == .room, "you pulled, so you pressed nothing")

        try pointer(.leftMouseDown, there)
        try pointer(.leftMouseUp, there)
        await day.until("a press takes you to Nova") { day.step.place != .room }
        day.step.goHome()
        pass(1)
        await day.until("you are home") { day.isHome }
    }

    /// Time passes for what is drawn too.
    private func pass(_ seconds: Double) { RunLoop.main.run(until: Date().addingTimeInterval(seconds)) }

    // MARK: What it looks like

    /// A white page must not wash the colours out: they are what the room is lit by.
    @Test func theLightIsTheColoursOfYourScreen() async throws {
        let screen = OwnScreen(id: 1, frame: CGRect(x: 0, y: 0, width: 1728, height: 1117))
        #expect(await screen.light(soft: 0.2, grey: 0.02) == nil, "no picture, no light")
        screen.show(Day.screen(864, 558))
        let light = NSBitmapImageRep(cgImage: try #require(await screen.light(soft: 0.2, grey: 0.02)))
        func colour(_ x: Double, _ y: Double) throws -> NSColor { try #require(light.colorAt(x: Int(Double(light.pixelsWide) * x), y: Int(Double(light.pixelsHigh) * y))?.usingColorSpace(.sRGB)) }
        #expect(try colour(0.05, 0.95).blueComponent > 0.6 && colour(0.95, 0.05).redComponent > 0.7)
        for (x, y) in [(0.3, 0.5), (0.5, 0.5), (0.7, 0.6)] { #expect(try colour(x, y).saturationComponent > 0.12, "there is a window at \(x), \(y), and its white or black shows") }
    }

    @Test func atHomeThePictureIsYourScreenToThePixel() async throws {
        let day = Day(["Nova", "Kai"])
        await day.open(["Nova"])
        day.desktops.open(actors: [])
        day.screens.open([OwnScreen(id: 1, frame: CGRect(x: 0, y: 0, width: 1728, height: 1117))], near: (4096, 30), far: (1280, 12))
        await day.until("its picture is there") { day.screens.all.first?.isSeen == true }
        #expect(day.step.place == .home)
        let drawn = try draw(day, 1728, 1117, dark: true, "step-back-home"), still = try #require(day.screens.all.first?.still())
        let real = NSBitmapImageRep(cgImage: still), scale = Double(drawn.pixelsWide) / Double(real.pixelsWide)
        var wrong = 0
        for x in stride(from: 8, to: real.pixelsWide - 8, by: 23) {
            for y in stride(from: 8, to: real.pixelsHigh - 8, by: 19) {
                let there = drawn.colorAt(x: Int((Double(x) + 0.5) * scale), y: Int((Double(y) + 0.5) * scale))
                let is_ = try #require(there?.usingColorSpace(.sRGB)), should = try #require(real.colorAt(x: x, y: y)?.usingColorSpace(.sRGB))
                let red = abs(is_.redComponent - should.redComponent), green = abs(is_.greenComponent - should.greenComponent), blue = abs(is_.blueComponent - should.blueComponent)
                if max(red, green, blue) > 0.12 { wrong += 1 }
            }
        }
        #expect(wrong < 40, "\(wrong) of about 1,100 places are not your screen (only the edges of lines may differ)")
    }

    /// Set XDIVE_CURSOR_PICTURES to a folder to look at the room: alone, with a few, with many, without desktops, and with somebody.
    @Test(arguments: [true, false]) func theRoomDrawsInBothLooks(_ dark: Bool) async throws {
        let looks = dark ? "dark" : "light"
        for (name, people, haveDesktops) in [("alone", 0, true), ("one", 1, true), ("five", 5, true), ("many", 60, true), ("faces", 26, false)] {
            let names = (0 ..< people + (haveDesktops ? min(people, 4) : 0)).map { ["Nova", "Kai", "Juno", "Rex", "Mira", "Theo", "Lena", "Ada", "Neon"][$0 % 9] + ($0 < 9 ? "" : " \($0)") }
            let day = Day(names, haveDesktops: haveDesktops)
            await day.open(haveDesktops ? Array(names.prefix(people)) : [])
            for desktop in day.desktops.desktops { _ = await day.desktops.surfaceHub.desktops.ready(desktop.id) }
            day.step.open()
            await day.until("you are in the room") { day.room }
            await day.until("everybody has a picture") { day.desktops.wallTiles().allSatisfy { $0.frameImage != nil } }
            await day.until("the light is on") { day.step.light != nil }
            _ = try draw(day, 1728, 1117, dark: dark, "step-back-\(name)-\(looks)", everyDot: false)
            if people == 5 {
                let start = day.spot(300, 230), rex = day.now.others[3].place
                day.step.pull(from: start, to: CGPoint(x: rex.midX, y: rex.midY), in: day.now)
                _ = try draw(day, 1728, 1117, dark: dark, "step-back-gives-\(looks)", everyDot: false)
                day.step.back()
                await day.until("it went back") { day.step.held == nil }
                day.step.letGo(in: day.now)
                day.step.go(to: .picture(day.desktops.wallTiles()[1].id))
                await day.until("you are there") { day.step.hasArrived }
                _ = try draw(day, 1728, 1117, dark: dark, "step-back-with-\(looks)", everyDot: false)
            }
            day.step.goHome()
            await day.until("you are home") { day.isHome }
        }
    }

    @discardableResult
    private func draw(_ day: Day, _ width: Double, _ height: Double, dark: Bool, _ name: String, everyDot: Bool = true) throws -> NSBitmapImageRep {
        let host = NSHostingView(rootView: RoomView(day.step).environment(\.livingAvatarStatic, true).transaction { $0.animation = nil })
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: width, height: height), styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        window.contentView = host
        defer { window.close() }
        host.layoutSubtreeIfNeeded()
        pass(0.2)
        let folder = ProcessInfo.processInfo.environment["XDIVE_CURSOR_PICTURES"]
        // Into a bitmap the processor computes every shadow, not the graphics chip: with 60 people on a Retina screen that was 194 s
        // of processor time, two thirds of all tests together. Laid out and drawn the same, with fewer dots, unless you want to look.
        let bitmap = try #require(everyDot || folder != nil ? host.bitmapImageRepForCachingDisplay(in: host.bounds)
            : NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(width / 2), pixelsHigh: Int(height / 2), bitsPerSample: 8, samplesPerPixel: 4,
                               hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        bitmap.size = host.bounds.size
        host.cacheDisplay(in: host.bounds, to: bitmap)
        let png = try #require(bitmap.representation(using: .png, properties: [:]))
        #expect(png.count > 20000, "\(name) is blank")
        if let folder { try png.write(to: URL(fileURLWithPath: folder).appendingPathComponent("\(name).png")) }
        return bitmap
    }
}
