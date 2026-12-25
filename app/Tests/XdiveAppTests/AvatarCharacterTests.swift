import AppKit
import ImageIO
import SwiftUI
import Testing
import XdiveCore
@testable import XdiveApp
@testable import XdiveClient

/// Each AI's own face: every set ships, a row carries the choice, every view draws it, and the card changes it.
/// Set XDIVE_WORLD_PICTURES to a folder to look. No window here is ever put on screen.
@MainActor
@Suite(.serialized)
struct AvatarCharacterTests {
    /// Three AIs as the service lists them after they were given faces from three sets, and one that never was.
    static func rows(given: [String?] = ["emoji/🦊", "flat-cool-animals/fox", "pastel-vinyl-toys/sky-seal"]) -> [[String: Any]] {
        let ais = [("Ada", "t3:faces-1"), ("Theo", "t3:faces-2"), ("Mira", "session:faces-3"), ("Dot", "session:faces-4")]
        return ais.enumerated().map { n, ai in
            var row: [String: Any] = ["id": "mcp_rust_\(n)_77\(n)", "name": ai.0, "canonical_key": ai.1, "on_call": true, "provider": "claude"]
            if n < given.count, let character = given[n] { row["character"] = character }
            return row
        }
    }

    /// Takes away what a test gave, since every view draws from the one shared store.
    static func forget() {
        AvatarStyleStore.shared.know(AppState.parseActors(from: rows(given: [])))
    }

    static func pixels(_ view: some View) throws -> Data {
        let renderer = ImageRenderer(content: view.environment(\.livingAvatarStatic, true).environment(\.colorScheme, .light))
        renderer.scale = 2
        let image = try #require(renderer.cgImage)
        // Drawn onto paper of our own: a picture's rows can end in bytes that were never written.
        let row = image.width * 4
        let colours = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        let paper = try #require(CGContext(data: nil, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: row,
                                           space: colours, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        paper.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        return Data(bytes: try #require(paper.data), count: row * image.height)
    }

    /// The furthest two pictures are apart in any one colour of any dot. The same picture drawn twice can be one step off.
    static func off(_ a: Data, _ b: Data) -> Int {
        a.count == b.count ? zip(a, b).reduce(0) { max($0, abs(Int($1.0) - Int($1.1))) } : 255
    }

    static func same(_ a: Data, _ b: Data) -> Bool { off(a, b) <= 2 }

    /// The face as any view asks for it: by a name alone. The eyes look straight ahead, or each name would look its own way.
    static func face(_ actorId: String) throws -> Data {
        try pixels(LivingActorAvatar(actorId: actorId, size: 44, showCornerBadge: false, lookOverride: .zero))
    }

    static func picture(_ character: String) throws -> Data {
        let wanted = try #require(AvatarCharacter(character))
        return try pixels(LivingActorAvatar(actorId: wanted.name, size: 44, showCornerBadge: false, lookOverride: .zero, styleOverride: wanted.style))
    }

    @Test func everySetShipsSmallAndIsFoundByItsFolder() throws {
        let folder = try #require(AvatarStyleRegistry.bundledPacksDirectoryURL())
        let registry = AvatarStyleRegistry(userCustomPackURL: nil, userCustomPacksDirectoryURL: nil)
        let fm = FileManager.default
        let sets = try fm.contentsOfDirectory(atPath: folder.path).filter { fm.fileExists(atPath: folder.appendingPathComponent("\($0)/style.json").path) }
        #expect(sets.count >= 7)
        #expect(Set(sets).isDisjoint(with: ["editorial-athletes", "brick-minifigs", "collegiate-mascots", "plush-fluffies", "risograph-marker"]),
                "drawn after real people, a trademark or one artist's work: never shipped")
        for gone in ["flat-cool-animals/avatars/chicken.webp", "retro-badge-animals/avatars/alligator.webp", "sport-ball-mascots/avatars/tennis-ball.webp"] {
            #expect(!fm.fileExists(atPath: folder.appendingPathComponent(gone).path), "\(gone)")
        }
        var bytes = 0, largest = 0, pictures = 0
        for set in sets {
            let style = try #require(registry.matchingDefinition(for: AvatarStylePreference(rawValue: set)), "\(set)")
            let manifest = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: folder.appendingPathComponent("\(set)/style.json"))) as? [String: Any])
            let files = try fm.contentsOfDirectory(atPath: folder.appendingPathComponent("\(set)/avatars").path)
            #expect(style.kind == .imagePack && style.title == manifest["name"] as? String, "\(set)")
            #expect(style.packAvatarURLs.count == files.count && (manifest["avatars"] as? [String])?.count == files.count, "\(set)")
            let licence = try #require(manifest["licence"] as? [String: Any], "\(set)")
            for line in ["name", "made_by", "made", "credit_line"] {
                #expect((licence[line] as? String)?.isEmpty == false, "\(set) says \(line)")
            }
            #expect(licence["may_pass_on"] as? Bool == style.mayPassOn, "\(set) says whether it may be passed on")
            for url in style.packAvatarURLs {
                let source = try #require(CGImageSourceCreateWithURL(url as CFURL, nil), "\(url.lastPathComponent)")
                let image = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil), "\(url.lastPathComponent)")
                largest = max(largest, image.width, image.height)
                bytes += try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
                pictures += 1
            }
        }
        print("MEASURED characters: \(sets.count) sets, \(pictures) pictures, \(bytes) bytes, largest side \(largest)")
        #expect(largest <= 384 && bytes < 25_000_000)
        #expect(registry.styles.first?.id == "illustrated-character", "everybody still starts with the same style")
        #expect(registry.matchingDefinition(for: AvatarStylePreference(rawValue: "dimensional"))?.id == "dimensional-studio",
                "a style saved under its old name is still found")
    }

    @Test func threeAIsAreDrawnWithTheirOwnFacesWhereverTheyAreNamed() throws {
        Self.forget()
        defer { Self.forget() }
        let names = ["Ada", "Theo", "Mira"]
        let before = try (names + ["Dot"]).map { try Self.face($0) }

        let actors = AppState.parseActors(from: Self.rows())
        #expect(actors.map(\.character) == ["emoji/🦊", "flat-cool-animals/fox", "pastel-vinyl-toys/sky-seal", nil])
        AvatarStyleStore.shared.know(actors)

        var own: [Data] = []
        for (actor, name) in zip(actors, names) {
            let wanted = try Self.picture(try #require(actor.character))
            // The list draws by the row's id (twice the same face gets "#v3"), a cursor by its name, a message by either.
            for key in [actor.id, "\(actor.id)#v3", try #require(actor.canonicalKey), name] {
                let drawn = try Self.face(key)
                #expect(Self.same(drawn, wanted), "\(name) drawn as \(key), off by \(Self.off(drawn, wanted))")
            }
            own.append(wanted)
        }
        for (n, face) in own.enumerated() {
            #expect(!own.dropFirst(n + 1).contains { Self.same($0, face) }, "three different faces")
            #expect(!before.contains { Self.same($0, face) }, "none of them the old one")
        }
        let dot = try Self.face("Dot")
        #expect(Self.same(dot, before[3]), "nobody chose for Dot")

        // Two AIs of one name: the name alone can't say whose face is meant.
        var twin = actors[3]
        twin.name = "Ada"
        AvatarStyleStore.shared.know([actors[0], twin])
        let nobodys = AvatarStyleStore.shared.character(for: "Ada")
        #expect(nobodys != AvatarStyleStore.shared.character(for: actors[0].id) && nobodys != AvatarStyleStore.shared.character(for: twin.id))
        #expect(AvatarStyleStore.shared.character(for: actors[0].id)?.text == "emoji/🦊")

        // A set that is gone leaves the face everybody has.
        AvatarStyleStore.shared.know(AppState.parseActors(from: Self.rows(given: ["gone-set/fox"])))
        let ada = try Self.face("Ada")
        #expect(Self.same(ada, before[0]))
    }

    @Test func aChoiceGoesToTheServiceTheWayARenameDoes() async throws {
        _ = NSApplication.shared
        defer { Self.forget() }
        let suite = "ai.xdive.tests.characters.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let state = AppState(store: defaults)
        var sent: [URLRequest] = []
        state.peerTransport = { request in
            sent.append(request)
            return (Data(), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }
        state.actors = AppState.parseActors(from: Self.rows(given: []))
        let ada = state.actors[0]
        state.setCharacter(of: ada, to: "bright-badge-animals/panda")
        #expect(state.actors[0].character == "bright-badge-animals/panda", "at once")
        #expect(AvatarStyleStore.shared.character(for: ada.id)?.text == "bright-badge-animals/panda", "every list that arrives reaches the faces")
        for _ in 0 ..< 200 where sent.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        let request = try #require(sent.first)
        // The service takes one layer of percent signs off, and must find the AI's own key under it.
        #expect(request.url?.absoluteString.removingPercentEncoding?.hasSuffix("/api/peers/t3:faces-1/identity") == true,
                "\(request.url?.absoluteString ?? "")")
        let data = try #require(request.httpBody)
        let body = try JSONSerialization.jsonObject(with: data) as? [String: String]
        #expect(body == ["character": "bright-badge-animals/panda"], "nothing but the face, so the AI keeps its name")
    }

    @Test func aPictureOfTheirOwnBecomesAFaceLikeAnyOther() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("xdive-own-picture-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        let file = home.appendingPathComponent("My Dog.png")
        let paper = try #require(CGContext(data: nil, width: 1200, height: 800, bitsPerComponent: 8, bytesPerRow: 0,
                                           space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        paper.setFillColor(red: 0.8, green: 0.4, blue: 0.1, alpha: 1)
        paper.fill(CGRect(x: 0, y: 0, width: 1200, height: 800))
        let image = try #require(paper.makeImage())
        try #require(NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])).write(to: file)

        let suite = "ai.xdive.tests.own-picture.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let packs = home.appendingPathComponent("avatar-styles")
        let store = AvatarStyleStore(defaults: defaults, registry: AvatarStyleRegistry(userCustomPackURL: nil, userCustomPacksDirectoryURL: packs))
        let added = try #require(store.addOwnPicture(file))
        try FileManager.default.removeItem(at: file)

        #expect(added.set == "your-pictures", "\(added.text)")
        #expect(added.name.hasPrefix("my-dog-"), "\(added.text)")
        let style = try #require(store.availableStyles.first { $0.id == added.set })
        #expect(style.title == "Your pictures" && style.isUserCustomPack)
        let kept = try #require(ImagePackAvatarRenderer.resolve(actorId: added.name, definition: style))
        let cut = try #require(kept.imageURL)
        let small = try #require(NSBitmapImageRep(data: Data(contentsOf: cut)))
        #expect(store.itemToPassOn(added) == nil, "nobody said this one may be passed on")
        #expect(small.pixelsWide == 384, "cut square and made small")
        #expect(small.pixelsHigh == 384)
        #expect(AvatarCharacterPicker.rows(of: store.availableStyles, matching: "my dog").map(\.characters) == [[added]])
    }

    @Test func oneSearchFindsSetsAndPictures() {
        let styles = AvatarStyleRegistry(userCustomPackURL: nil, userCustomPacksDirectoryURL: nil).styles
        let all = AvatarCharacterPicker.rows(of: styles, matching: "")
        #expect(all.count >= 7, "only sets of pictures, one row each")
        #expect(AvatarCharacterPicker.rows(of: styles, matching: "vinyl").map(\.id) == ["pastel-vinyl-toys"])
        #expect(AvatarCharacterPicker.rows(of: styles, matching: "vinyl")[0].characters.count == 24)
        let foxes = AvatarCharacterPicker.rows(of: styles, matching: " Fox ").flatMap(\.characters).map(\.text)
        #expect(foxes.contains("flat-cool-animals/fox") && foxes.contains("emoji/🦊"), "\(foxes)")
        #expect(foxes.allSatisfy { $0.contains("fox") || $0 == "emoji/🦊" }, "\(foxes)")
        #expect(AvatarCharacterPicker.rows(of: styles, matching: "zzzz").isEmpty)
    }

    @Test func everyEmojiIsACharacter() throws {
        let store = AvatarStyleStore.shared
        let styles = store.availableStyles
        let emoji = try #require(styles.first { $0.everyEmoji }, "no set says every_emoji")
        func found(_ words: String) -> [String] {
            AvatarCharacterPicker.rows(of: styles, matching: words).first { $0.id == emoji.id }?.characters.map(\.name) ?? []
        }
        #expect(found("fox") == ["🦊"])
        #expect(found("robot").contains("🤖"))
        #expect(found("ghost") == ["👻"])
        // A flag and somebody with a job are many code points, and are offered as they are typed.
        #expect(found("🇨🇦") == ["🇨🇦"])
        #expect(found("🧑\u{200D}🚀") == ["🧑\u{200D}🚀"])
        let all = found("")
        let dog = try #require(all.firstIndex(of: "🐶")), smile = try #require(all.firstIndex(of: "😀"))
        let party = try #require(all.firstIndex(of: "🎉"))
        let once: Int = Set(all).count
        #expect(all.count > 1100, "\(all.count)")
        #expect(once == all.count)
        #expect(dog < smile, "animals and faces first")
        #expect(smile < party)

        // One with a picture of its own, one the system draws, and one that reads as text without its mark.
        let fox = try #require(ImagePackAvatarRenderer.resolve(actorId: "🦊", definition: emoji))
        #expect(fox.imageURL?.lastPathComponent == "1f98a.webp")
        let flamingo = try #require(ImagePackAvatarRenderer.resolve(actorId: "🦩", definition: emoji))
        #expect(flamingo.imageURL == nil && flamingo.emoji == "🦩")
        #expect(AvatarEmoji.named("2764") == "\u{2764}\u{FE0F}")
        #expect(AvatarEmoji.named("painter") == nil)
        let empty = try Self.pixels(Color.clear.frame(width: 44, height: 44))
        var drawn: [Data] = []
        for one in ["🦊", "🦩", "\u{2764}\u{FE0F}"] {
            let picture = try Self.picture("emoji/\(one)")
            #expect(!Self.same(picture, empty), "\(one) draws nothing")
            #expect(!drawn.contains { Self.same($0, picture) }, "\(one) draws the same as another")
            drawn.append(picture)
        }

        // Sent to a friend as the picture, or as the emoji itself; never from a set that says no.
        #expect((store.itemToPassOn(AvatarCharacter(set: "emoji", name: "🦊")) as? URL)?.lastPathComponent == "1f98a.webp")
        #expect(store.itemToPassOn(AvatarCharacter(set: "emoji", name: "🦩")) as? String == "🦩")
        #expect(store.itemToPassOn(AvatarCharacter(set: "flat-cool-animals", name: "fox")) == nil)
    }

    // MARK: - The card

    /// Presses the control a screen reader knows by this name, as a click on it would.
    private static func pressControl(_ label: String, in view: NSView?) throws {
        _ = try control(label, in: view).perform(NSSelectorFromString("accessibilityPerformPress"))
    }

    private static func control(_ label: String, in view: NSView?) throws -> NSObject {
        func find(_ element: Any?, depth: Int) -> NSObject? {
            guard let element = element as? NSObject, depth < 60 else { return nil }
            func ask(_ name: String) -> Any? {
                let question = NSSelectorFromString(name)
                return element.responds(to: question) ? element.perform(question)?.takeUnretainedValue() : nil
            }
            if ask("accessibilityLabel") as? String == label, element.responds(to: NSSelectorFromString("accessibilityPerformPress")) {
                return element
            }
            for child in (ask("accessibilityChildren") as? [Any]) ?? [] {
                if let found = find(child, depth: depth + 1) { return found }
            }
            return nil
        }
        return try #require(find(view, depth: 0), "no control is called \(label), only \(labels(in: view))")
    }

    private static func panel(of glance: ActorHoverGlanceController) throws -> NSPanel {
        try #require(Mirror(reflecting: glance).children.first { $0.label == "panel" }.flatMap { $0.value as? NSPanel })
    }

    private static func settleCard(_ glance: ActorHoverGlanceController) async throws {
        for _ in 0 ..< 12 {
            try panel(of: glance).contentView?.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(40))
        }
    }

    private static func snapshot(_ glance: ActorHoverGlanceController) throws -> NSBitmapImageRep {
        let view = try #require(try panel(of: glance).contentView)
        view.layoutSubtreeIfNeeded()
        let picture = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: picture)
        return picture
    }

    /// The colours of the face at the card's top left, as far apart as two pictures of it are.
    private static func faceDifference(_ a: NSBitmapImageRep, _ b: NSBitmapImageRep) -> Double {
        // The face is 28 points, inside the card's padding, below the room the panel leaves for the shadow.
        let scale = Double(a.pixelsWide) / Double(a.size.width)
        let left = Int((ActorHoverGlancePlacement.shadowHorizontal + ActorHoverGlanceCard.horizontalPadding) * scale)
        let top = Int((ActorHoverGlancePlacement.shadowTop + ActorHoverGlanceCard.horizontalPadding) * scale)
        var sum = 0.0, count = 0.0
        for x in left ..< left + Int(28 * scale) {
            for y in top ..< top + Int(56 * scale) {
                guard let p = a.colorAt(x: x, y: y), let q = b.colorAt(x: x, y: y) else { continue }
                sum += abs(p.redComponent - q.redComponent) + abs(p.greenComponent - q.greenComponent) + abs(p.blueComponent - q.blueComponent)
                count += 1
            }
        }
        return count == 0 ? 0 : sum / count
    }

    private static func keep(_ picture: NSBitmapImageRep, as name: String, on ground: NSColor) throws {
        guard let folder = ProcessInfo.processInfo.environment["XDIVE_WORLD_PICTURES"] else { return }
        let image = try #require(picture.cgImage)
        let size = CGRect(x: 0, y: 0, width: image.width, height: image.height)
        let paper = try #require(CGContext(data: nil, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: 0,
                                           space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        paper.setFillColor(ground.cgColor)
        paper.fill(size)
        paper.draw(image, in: size)
        let out = NSBitmapImageRep(cgImage: try #require(paper.makeImage()))
        try #require(out.representation(using: .png, properties: [:])).write(to: URL(fileURLWithPath: folder).appendingPathComponent(name))
    }

    @Test func aClickOnTheCardsFaceOpensTheSetsAndAClickOnAFaceKeepsIt() async throws {
        _ = NSApplication.shared
        UserDefaults.standard.register(defaults: ["NSAutoFillHeuristicsEnabled": false])
        Self.forget()
        let store = AvatarStyleStore.shared
        var kept: [String] = []
        store.keepCharacter = { actor, character in kept.append("\(actor.id) \(character)") }
        var sent: [Any] = []
        let share = store.passOn
        store.passOn = { sent.append($0) }
        defer {
            store.passOn = share
            store.keepCharacter = nil
            Self.forget()
        }
        // She starts with a drawn face, which looks like none of the pictures. What everybody is given depends on who else is here.
        let own = AvatarCharacter("illustrated-character/Ada"), ada = AppState.parseActors(from: Self.rows(given: [own?.text]))[0]
        store.know([ada])
        let glance = ActorHoverGlanceController(hoverDelayMs: 0, captureSnapshot: { _, _ in nil })
        glance.ordersPanelFront = false
        // A card opened by a click closes once the pointer leaves it, and the person is using theirs.
        glance.pointer = { .zero }
        defer { glance.dismissImmediately() }
        let screen = try #require(NSScreen.screens.first).visibleFrame
        let anchor = CGRect(x: screen.midX, y: CGDisplayBounds(CGMainDisplayID()).height - screen.maxY + 40, width: 80, height: 28)
        glance.presentImmediately(actor: ada, anchorRect: anchor)
        // The pictures are taken light and dark, whatever this computer is set to.
        try Self.panel(of: glance).appearance = NSAppearance(named: .aqua)
        try await Self.settleCard(glance)
        let closed = try Self.panel(of: glance).frame
        let plain = try Self.snapshot(glance)

        try await withAScreenReader {
            try Self.pressControl("Change Ada's face", in: try Self.panel(of: glance).contentView)
            try await Self.settleCard(glance)
            #expect(glance.state.characterExpanded && glance.state.isInteracting, "it stays while the pointer is elsewhere")
            let open = try Self.panel(of: glance).frame
            print("MEASURED characters: card \(closed.size) closed, \(open.size) with the sets")
            #expect(open.height >= closed.height + AvatarCharacterPicker.listHeight)
            // Nothing in it is wider than the card, which would push everything off its middle.
            let card = try Self.panel(of: glance).frame.insetBy(dx: ActorHoverGlancePlacement.shadowHorizontal + ActorHoverGlanceCard.horizontalPadding - 1, dy: 0)
            for name in ["Surprise me", "Your picture"] {
                let at = try Self.control(name, in: try Self.panel(of: glance).contentView).value(forKey: "accessibilityFrame") as? NSRect
                let inside = try #require(at, "\(name) says where it is")
                #expect(inside.minX >= card.minX && inside.maxX <= card.maxX, "\(name) at \(inside), the card's room \(card)")
            }

            // Resting on a face shows it on the card without keeping it.
            let opened = try Self.snapshot(glance)
            store.tryOn(AvatarCharacter("bright-badge-animals/alligator"), for: ada)
            try await Self.settleCard(glance)
            let tried = try Self.snapshot(glance)
            let changed = Self.faceDifference(opened, tried)
            print("MEASURED characters: the card's face changed by \(changed)")
            #expect(changed > 0.1 && kept.isEmpty, "\(changed)")
            store.stopTrying(AvatarCharacter(set: "bright-badge-animals", name: "alligator"))
            #expect(store.character(for: ada.id) == own)

            try Self.pressControl("alligator", in: try Self.panel(of: glance).contentView)
            try await Self.settleCard(glance)
        }
        #expect(kept == ["\(ada.id) bright-badge-animals/alligator"])
        #expect(store.character(for: ada.id)?.text == "bright-badge-animals/alligator" && !glance.state.characterExpanded)
        // The set folds away and the picture comes in on their own time, which is longer on a busy computer.
        var after = try Self.snapshot(glance)
        for _ in 0 ..< 20 where Self.faceDifference(plain, after) <= 0.1 {
            try await Self.settleCard(glance)
            after = try Self.snapshot(glance)
        }
        #expect(Self.faceDifference(plain, after) > 0.1, "the face stays")
        try Self.keep(plain, as: "card-before.png", on: Self.paper)
        try Self.keep(after, as: "card-after.png", on: Self.paper)

        // The panel as it is seen, with the chosen one marked. One from a shipped set that may be sent on: a folder of
        // the person's own with a set's name takes its place, and says nothing about passing it on.
        let sendable = try #require(store.availableStyles.first { $0.mayPassOn && !$0.isUserCustomPack && !$0.everyEmoji })
        let picture = try #require(sendable.packAvatarURLs.first)
        store.choose(AvatarCharacter(set: sendable.id, name: picture.deletingPathExtension().lastPathComponent), for: ada)
        glance.state.characterExpanded = true
        try await Self.settleCard(glance)
        try await withAScreenReader {
            try await Self.settleCard(glance)
            let panel = try Self.panel(of: glance)
            let share = try #require(try Self.control("Send to a friend", in: panel.contentView).value(forKey: "accessibilityFrame") as? NSRect)
            #expect(share.maxX <= panel.frame.maxX - ActorHoverGlancePlacement.shadowHorizontal - ActorHoverGlanceCard.horizontalPadding + 1,
                    "all three fit on one line: \(share) in \(panel.frame)")
            try Self.pressControl("Send to a friend", in: panel.contentView)
        }
        #expect((sent.first as? URL)?.lastPathComponent == picture.lastPathComponent, "\(sent)")
        try Self.keep(try Self.snapshot(glance), as: "panel-light.png", on: Self.paper)
        try Self.panel(of: glance).appearance = NSAppearance(named: .darkAqua)
        try await Self.settleCard(glance)
        try Self.keep(try Self.snapshot(glance), as: "panel-dark.png", on: NSColor(srgbRed: 0.07, green: 0.07, blue: 0.09, alpha: 1))

        // One from a set nobody has said may be shared: it can't be sent, and the card says why.
        try Self.panel(of: glance).appearance = NSAppearance(named: .aqua)
        let fox = AvatarCharacter(set: "flat-cool-animals", name: "fox")
        store.choose(fox, for: ada)
        glance.state.characterExpanded = true
        try await Self.settleCard(glance)
        #expect(store.itemToPassOn(fox) == nil)
        try await withAScreenReader {
            try await Self.settleCard(glance)
            let said = labels(in: try Self.panel(of: glance).contentView)
            #expect(said.contains(AvatarCharacterPicker.mayNotBeShared), "\(said.suffix(12))")
        }
        try Self.keep(try Self.snapshot(glance), as: "panel-may-not-send.png", on: Self.paper)
    }

    private static let paper = NSColor(srgbRed: 0.96, green: 0.94, blue: 0.91, alpha: 1)
}
