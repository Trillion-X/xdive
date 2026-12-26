import AppKit
import SwiftUI
import XCTest
@testable import MomentMaker
@testable import ScreenLookMacChrome

/// Draws every state of the maker into MOMENT_PICTURES, light and dark, to be looked at. No window is ever shown.
@MainActor
final class MomentMakerPictures: XCTestCase {
    private var made: MadeUpHost!
    private var look: MacLook!
    private var folder: URL!
    private var defaults: UserDefaults!
    private let suite = "moment-maker-pictures-\(UUID().uuidString)"

    override func setUp() async throws {
        guard let path = ProcessInfo.processInfo.environment["MOMENT_PICTURES"] else { throw XCTSkip("MOMENT_PICTURES names no folder") }
        folder = URL(fileURLWithPath: path)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        made = MadeUpHost()
        look = try MadeUp.look()
        // As an app does at its start: a menu or a tooltip is drawn outside of the view that was given a look.
        MacLook.current = look
        defaults = UserDefaults(suiteName: suite)
        defaults.set(true, forKey: "moment-maker.escape-was-said")
    }

    override func tearDown() async throws {
        defaults?.removePersistentDomain(forName: suite)
    }

    private func panel(typed: String = "") async -> MomentMakerModel {
        let model = MomentMakerModel(host: made.host, look: look, remember: defaults)
        model.typed = typed
        model.look()
        await model.settled()
        return model
    }

    private func draw(_ name: String, _ model: MomentMakerModel) async throws {
        try await draw(name, Panel(model: model, look: look), CGSize(width: 588, height: 740))
    }

    /// As it stands in a small menu on a small screen.
    private func small(_ name: String, _ model: MomentMakerModel) async throws {
        try await draw(name, Panel(model: model, look: look, size: CGSize(width: 480, height: 480)), CGSize(width: 520, height: 520))
    }

    func testInASmallMenu() async throws {
        try await small("small-panel", panel())
        try await small("small-card", open())
        try await small("small-picture", open("do.1.play"))
        try await small("small-material", open("do.1.with.material"))
        try await small("small-place", open("where"))
        try await small("small-send", open { $0.startSending() })
        made.says = MadeUp.realSentence("sixteen/cha-ching")
        try await small("small-real-card", open())
        try await small("small-real-card-picking", open("at.5"))
    }

    private func draw<V: View>(_ name: String, _ view: V, _ size: CGSize) async throws {
        let drawn = [("light", ColorScheme.light), ("dark", .dark)].map { word, scheme in
            let framed = view
                .frame(width: size.width, height: size.height)
                .background(scheme == .dark ? Color(white: 0.17) : Color(white: 0.84))
                .environment(\.colorScheme, scheme)
                .environment(\.macLook, look)
                .environment(\.livingFaceStill, true)
                .transaction { $0.disablesAnimations = true }
            let host = NSHostingView(rootView: framed)
            let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: .borderless, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.appearance = NSAppearance(named: scheme == .dark ? .darkAqua : .aqua)
            window.contentView = host
            return (word: word, host: host, window: window)
        }
        func picture(of host: NSView) throws -> NSBitmapImageRep {
            let rep = try XCTUnwrap(NSBitmapImageRep(
                bitmapDataPlanes: nil, pixelsWide: Int(size.width * 2), pixelsHigh: Int(size.height * 2), bitsPerSample: 8, samplesPerPixel: 4,
                hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
            ))
            rep.size = size
            host.cacheDisplay(in: host.bounds, to: rep)
            return rep
        }
        // The first drawing measures, and what it measured moves things into place. A window nobody sees moves nothing by itself,
        // such as the fade at the end of a list, so it is drawn in between, and again once that has come to rest.
        for step in 1...12 {
            for one in drawn {
                one.host.layoutSubtreeIfNeeded()
                if step % 4 == 0 { _ = try picture(of: one.host) }
            }
            try await Task.sleep(nanoseconds: 40_000_000)
        }
        for (word, host, window) in drawn {
            let rep = try picture(of: host)
            XCTAssertFalse(window.isVisible)
            try XCTUnwrap(rep.representation(using: .png, properties: [:])).write(to: folder.appendingPathComponent("\(name)-\(word).png"))
            window.contentView = nil
            window.close()
        }
    }

    func testThePanel() async throws {
        try await draw("panel", panel())

        let keyboard = await panel()
        _ = keyboard.press(.down)
        _ = keyboard.press(.down)
        try await draw("panel-tile-under-the-pointer", keyboard)

        try await draw("panel-finding", panel(typed: "rain"))
        try await draw("panel-finding-one", panel(typed: "disco"))
        try await draw("panel-may-make", panel(typed: "make it rain tacos"))

        made.groups = []
        try await draw("panel-nothing-yet", panel())
        made.groups = MadeUp.shelf
    }

    func testTheRealMoments() async throws {
        made.groups = MadeUp.packs
        XCTAssertGreaterThan(MadeUp.packs.flatMap(\.items).count, 50)
        try await draw("real-panel", panel())
        try await draw("real-finding", panel(typed: "rain"))
        made.says = MadeUp.realSentence("sixteen/cha-ching")
        XCTAssertGreaterThan(made.says!.count, 10)
        try await draw("real-card", open())
        try await draw("real-card-picking", open("at.5"))
    }

    func testWordsThatBringTheirChoices() async throws {
        made.says = MadeUp.choosing
        for (name, at) in [("who", "who"), ("costume", "blanks.costume.start"), ("quiet", "how.quiet"), ("spot", "do.1.with.place")] {
            try await draw("choose-\(name)", open(at))
            try await small("small-choose-\(name)", open(at))
        }
    }

    func testMaking() async throws {
        made.makes = { _, _ in
            try await Task.sleep(nanoseconds: 60_000_000_000)
            return MadeUp.tacos
        }
        let model = await panel(typed: "make it rain tacos")
        model.make()
        try await draw("making", model)

        made.makes = { _, _ in MadeUp.tacos }
        let done = await panel(typed: "make it rain tacos")
        done.make()
        await done.settled()
        try await draw("made", done)

        made.makes = { _, _ in throw MadeUpHost.No() }
        let wrong = await panel(typed: "make it rain tacos")
        wrong.make()
        await wrong.settled()
        try await draw("made-wrong", wrong)
    }

    func testRunning() async throws {
        defaults.removeObject(forKey: "moment-maker.escape-was-said")
        let one = await panel()
        one.running = [MomentItem(moment: MadeUp.coins)]
        try await draw("running-first-time", one)
        let more = await panel()
        more.running = MadeUp.shelf[1].items
        try await draw("running-four", more)
        let long = await panel()
        long.running = [MomentItem(moment: MadeUp.row("l", "The very long name of a moment, 40 signs", "x", [("🎂", 1, 0.4)], "#EC4899"))]
        try await draw("running-long-name", long)
    }

    func testManyAndLong() async throws {
        let emoji = Array("🎈🎂🌮🍕🚀🐶🦄🌈🔥⭐🍩🎸🐙🦖🌵🏀")
        let colours = ["#7C4DFF", "#EC4899", "#2563EB", "#16A34A", "#F97316", "#2B2F5B", "#D9A441"]
        let many = (0..<300).map { index -> MomentItem in
            let name = index % 9 == 4 ? "The very long name of a moment, 40 signs" : "Moment \(index)"
            let times = index % 3 == 0 ? 12 : 1
            let picture = String(emoji[index % emoji.count])
            return MomentItem(moment: MadeUp.row("m\(index)", name, "Something happens.", [(picture, times, 0.2)], colours[index % colours.count]))
        }
        made.groups = [MomentGroup(id: "all", name: "Yours", items: many)]
        let start = Date()
        try await draw("three-hundred", panel())
        print("300 moments, two pictures: \(Date().timeIntervalSince(start)) s")
    }

    private func open(_ at: String? = nil, _ then: (MomentCardModel) async -> Void = { _ in }) async -> MomentMakerModel {
        let model = await panel()
        model.change(model.sections[0].tiles[0])
        let card = model.card!
        card.clipboard = MomentClipboard(holds: { true }, read: { nil })
        await card.settled()
        if let at { card.toggle(at) }
        await card.settled()
        await then(card)
        await card.settled()
        return model
    }

    func testTheCard() async throws {
        try await draw("card", open())
        try await draw("card-picture", open("do.1.play"))
        try await draw("card-material", open("do.1.with.material") { card in
            _ = card.press(.down)
            for _ in 0..<3 { _ = card.press(.right) }
        })
        try await draw("card-how-many", open("do.1.with.many"))
        try await draw("card-how-many-exact", open("do.1.with.many") { _ = $0.press(.tab) })
        try await draw("card-sound", open("do.0.play"))
        try await draw("card-place", open("where"))
        try await draw("card-place-keys", open("where") { card in for _ in 0..<4 { _ = card.press(.down) } })
        try await draw("card-event", open("when.0"))
        try await draw("card-words", open("when.0") { $0.take(.words("said")) })
        try await draw("card-then", open(MomentCardModel.after))
        try await draw("card-kept", open("where") { card in
            card.take(.words("corner"))
            card.close()
            card.keep()
        })
        made.makes = { _, _ in throw MadeUpHost.No() }
        try await draw("card-wrong", open { card in
            card.said = "backwards, and with my dog"
            card.say()
        })
    }

    func testTheHead() async throws {
        made.hasHead = true
        try await draw("head", open())
        try await draw("head-icon", open("icon"))
        try await draw("head-icon-keys", open("icon") { card in for _ in 0..<2 { _ = card.press(.down) } })
        try await draw("head-icon-search", open("icon") { $0.search = "star" })
        try await draw("head-symbol", open("icon") { card in
            card.take(.words("symbol:medal.fill"))
            card.close()
        })
        try await draw("head-name", open("name"))
        try await draw("head-group", open("group"))
        try await draw("head-colour", open("colour"))
        try await small("small-head-icon", open("icon"))
        try await small("small-head-group", open("group"))
    }

    func testSending() async throws {
        try await draw("send", open { $0.startSending() })
        try await draw("send-answers", open { card in
            card.startSending()
            await card.settled()
            card.heard("sam", MomentAnswer("Playing for Sam", plays: true))
            card.heard("mia", MomentAnswer("Mia is busy, it waits"))
            card.heard("ada", MomentAnswer("Not now"))
            card.send(to: card.friends![2])
        })
        made.films = { row, video, said in
            said(video.id == "video.tall" ? 0.35 : 0.8)
            struct No: LocalizedError { var errorDescription: String? { "The disk is full." } }
            if video.id == "video.clear" { throw No() }
            if video.id == "video.tall" { try await Task.sleep(nanoseconds: 60_000_000_000) }
            return URL(fileURLWithPath: "/dev/null")
        }
        try await draw("send-videos", open { $0.startSending() })
        try await small("small-send-videos", open { $0.startSending() })
        func filmed(_ card: MomentCardModel) async {
            card.startSending()
            await card.settled()
            card.film(card.videos[0])
            card.film(card.videos[2])
            card.film(card.videos[1])
            try? await Task.sleep(nanoseconds: 200_000_000)
            card.rest(on: card.videos[0])
        }
        try await draw("send-filming", open(nil, filmed))
        made.people = []
        try await draw("send-nobody", open { $0.startSending() })
        made.hasFriends = false
        try await draw("send-only-videos", open(nil, filmed))
    }

    func testTheWheel() async throws {
        let items = MadeUp.shelf.flatMap(\.items)
        let size = MomentWheel.size(look)
        let rest = MomentWheelModel(items: items, host: made.host, look: look)
        try await draw("wheel", MomentWheel(model: rest, host: made.host), size)
        rest.move(to: CGSize(width: 80, height: 0))
        try await draw("wheel-pointed", MomentWheel(model: rest, host: made.host), size)
        let real = ["cha-ching", "first-snow", "koi-circle", "high-five", "kite-in-the-wind", "done", "moonrise", "coin-pile"]
        let all = MadeUp.packs.flatMap(\.items)
        let wheel = MomentWheelModel(items: real.compactMap { id in all.first { $0.id == id } }, host: made.host, look: look)
        XCTAssertEqual(wheel.items.count, 8)
        try await draw("wheel-real", MomentWheel(model: wheel, host: made.host), size)
    }

    func testTheSwitch() async throws {
        made.hasHead = true
        // Every ground there is, so it can be seen whether the switch is.
        made.groups = MadeUp.shelf.map { group in
            var group = MomentGroup(id: group.id, name: group.name, items: group.items, isReadyMade: group.id != "yours")
            for index in group.items.indices { group.items[index].value = MadeUp.waiting(group.items[index].value, for: index % 2 == 0 ? "sale" : "work.done") }
            return group
        }
        made.on = ["gold-rain", "coffee", "snow-day", "sleigh", "jingle", "confetti", "disco"]
        let model = await panel()
        try await draw("switch-panel", model)
        _ = model.press(.down)
        for _ in 0..<2 { _ = model.press(.down) }
        try await draw("switch-panel-on-under-the-pointer", model)
        _ = model.press(.right)
        try await draw("switch-panel-off-under-the-pointer", model)
        made.on = []
        try await draw("switch-panel-none-on", panel())
        try await draw("switch-card-off", open())
        made.on = ["gold-rain"]
        try await draw("switch-card-on", open())
        try await small("small-switch-card", open())
        try await draw("switch-card-changed", open { card in
            card.toggle("where")
            card.take(.words("corner"))
            card.close()
        })
        try await draw("switch-card-kept", open { card in
            card.toggle("where")
            card.take(.words("corner"))
            card.close()
            card.turn(true)
        })
        made.groups[0].items[0].value = MadeUp.birthday
        try await draw("switch-card-asks", open { $0.turn(true) })
        made.groups[0].items[0].value = MadeUp.waiting(MadeUp.goldRain, for: "sale")
        let thrown = await open()
        thrown.throwAway()
        await thrown.settled()
        XCTAssertNotNil(thrown.thrown, "the picture has to show the line with Undo")
        try await draw("thrown-away", thrown)
        let words = "when I make a sale, make tacos rain"
        made.makes = { _, _ in MadeUp.waiting(MadeUp.tacos, for: "sale") }
        let done = await panel(typed: words)
        done.make()
        await done.settled()
        try await draw("switch-made", done)
        made.groups = MadeUp.packs
        made.on = Set(MadeUp.packs.flatMap(\.items).filter { MadeUp.comes($0.value) != nil }.enumerated().filter { $0.offset % 2 == 0 }.map(\.element.id))
        try await draw("switch-real-panel", panel())
    }

    func testTheParts() async throws {
        let parts = VStack(alignment: .leading, spacing: 20) {
            SymbolPicker(chosen: "heart.fill", tint: .pink) { _ in }
            ColourPicker(chosen: "#2563EB") { _ in }
            FoldingHeader(text: "Open", isFolded: false) {}
            FoldingHeader(text: "Folded", isFolded: true) {}
            PictureTileGrid {
                PictureTileDrawing(title: "At rest") { MadeUp.picture("🎂")?.resizable().scaledToFit() }
                PictureTileDrawing(title: "Under the pointer", hovered: true) { MadeUp.picture("🎂")?.resizable().scaledToFit() }
                PictureTileDrawing(title: "The keyboard is on it", hovered: true, isHere: true) { MadeUp.picture("🎂")?.resizable().scaledToFit() }
                PictureTileDrawing(title: "Chosen", isChosen: true) { MadeUp.picture("🎂")?.resizable().scaledToFit() }
            }
        }
        .padding(20)
        try await draw("parts", parts, CGSize(width: 548, height: 460))
    }
}

/// The maker on the ground of the menu's own popover, which the app gives it.
private struct Panel: View {
    let model: MomentMakerModel
    let look: MacLook
    var size: CGSize?
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 14, style: .continuous)
        MomentMakerPanel(model: model, size: size)
            .background(alignment: .top) { PrismaticLiquidGlassHorizon(width: size?.width ?? 548) }
            .background(look.colour(LookColour(both: "popover_glass_backing"), scheme: scheme))
            .clipShape(shape)
            .overlay { shape.strokeBorder(look.colour(LookColour(both: "glass_border"), scheme: scheme), lineWidth: 0.75) }
            .shadow(color: .black.opacity(0.25), radius: 14, y: 6)
    }
}
