import Foundation
import Testing
import XdiveClient
import XdiveCore
@testable import XdiveApp

/// Every AI has one face: the same wherever it is drawn, after it connects anew, whoever else comes, and tomorrow.
@MainActor @Suite struct OneFaceTests {
    static func defaults() -> UserDefaults { UserDefaults(suiteName: "faces-\(UUID().uuidString)")! }

    static func store(_ style: AvatarStylePreference?, _ defaults: UserDefaults? = nil) -> AvatarStyleStore {
        let store = AvatarStyleStore(defaults: defaults ?? Self.defaults(), registry: .shared)
        store.style = style
        return store
    }

    static func ai(_ n: Int, connection: Int = 1, name: String? = nil) -> ActorSeen {
        ActorSeen(id: "mcp_\(connection)_\(n)", name: name ?? "Ai\(n)", voice: nil, working_on: nil, speaking: false, provider: "anthropic", canonicalKey: "session:\(n)")
    }

    /// Nil: from any family, as everybody starts.
    static let styles: [AvatarStylePreference?] = [nil, .illustratedCharacter, .vrm, .globs, .agentShape, .dimensionalStudio]

    @Test(arguments: styles)
    func itStaysTheSame(_ style: AvatarStylePreference?) {
        let defaults = Self.defaults(), store = Self.store(style, defaults)
        store.know((0 ..< 6).map { Self.ai($0) })
        let faces = (0 ..< 6).map { store.face(for: "mcp_1_\($0)") }
        #expect((0 ..< 6).map { store.face(for: "session:\($0)") } == faces, "by its lasting key")
        #expect((0 ..< 6).map { store.face(for: "Ai\($0)") } == faces, "by its name, as a cursor asks")

        for count in 7 ... 30 { store.know((0 ..< count).reversed().map { Self.ai($0) }) }
        #expect((0 ..< 6).map { store.face(for: "Ai\($0)") } == faces, "whoever else comes, in whatever order")
        store.know((0 ..< 6).map { Self.ai($0, connection: 2) })
        #expect((0 ..< 6).map { store.face(for: "mcp_2_\($0)") } == faces, "after it connected anew")
        store.know(Self.ai(40))
        #expect((0 ..< 6).map { store.face(for: "mcp_2_\($0)") } == faces, "when one more joins")

        let tomorrow = Self.store(style, defaults)
        #expect((0 ..< 6).map { tomorrow.face(for: "session:\($0)") } == faces, "in the bell, before anybody is back")
        tomorrow.know((0 ..< 6).reversed().map { Self.ai($0, connection: 3) })
        #expect((0 ..< 6).map { tomorrow.face(for: "mcp_3_\($0)") } == faces, "after a restart")
    }

    /// "Why do I have to be forced that all the characters are from one avatar set": many families, and everybody has one from any.
    @Test func everybodysCharacterComesFromAnyFamily() throws {
        let defaults = Self.defaults()
        // What was saved when there was one family for everybody.
        defaults.set("globs", forKey: "xdive.avatarStyle")
        let store = AvatarStyleStore(defaults: defaults, registry: AvatarStyleRegistry(userCustomPackURL: nil, userCustomPacksDirectoryURL: nil))
        #expect(store.style == nil)
        let ais = (0 ..< 32).map { Self.ai($0) }
        store.know(ais)
        let given = try ais.map { try #require(store.character(for: $0.id)) }
        let families = Set(store.availableStyles.filter { $0.kind == .imagePack && !$0.everyEmoji || $0.kind == .illustratedCharacter || $0.kind == .globs }.map(\.id))
        #expect(families.count >= 7 && Set(given.prefix(8).map(\.set)).count == min(8, families.count), "each of the first from another family")
        #expect(Set(given.map(\.set)) == families && Set(given).count == 32, "all families, and nobody looks like somebody else")
        #expect(Set(given.map(\.name)).count >= 30, "hardly two foxes")
        for (ai, one) in zip(ais, given) {
            #expect(store.character(for: "\(ai.canonicalKey!)") == one && store.character(for: ai.name) == one && store.character(for: store.face(for: ai.id)) == one)
            let style = try #require(store.registry.matchingDefinition(for: one.style))
            #expect(style.kind != .imagePack || style.packAvatarURLs.contains { $0.deletingPathExtension().lastPathComponent == one.name })
        }
        // Any one from any family for one of them. The others keep theirs, and it gets its old one back.
        let fox = AvatarCharacter(set: "flat-cool-animals", name: "fox")
        store.choose(fox, for: ais[3])
        #expect(store.character(for: "Ai3") == fox && store.worn(by: "mcp_1_3") == fox && store.character(for: "Ai4") == given[4])
        store.choose(nil, for: ais[3])
        #expect(store.character(for: "Ai3") == given[3])
        // Somebody nobody here knows has one too, always the same.
        #expect(store.character(for: "Codex #2") != nil && store.character(for: "Codex #2") == AvatarStyleStore(defaults: Self.defaults(), registry: store.registry).character(for: "Codex #2"))
        // One family for everybody, if you want that, and back.
        store.style = .globs
        #expect(store.character(for: "Ai3") == nil && AvatarStylePreference.load(from: defaults) == .globs)
        store.style = nil
        #expect(ais.map { store.character(for: $0.id) } == given && AvatarStylePreference.load(from: defaults) == nil)
    }

    /// A folder with pictures is a family like any other. When it is gone, whoever had one of it gets another.
    @Test func yourOwnPicturesAreAFamily() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("xdive-families-\(UUID().uuidString)")
        let avatars = home.appendingPathComponent("my-friends/avatars")
        try FileManager.default.createDirectory(at: avatars, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        let from = try #require(AvatarStyleRegistry.bundledPacksDirectoryURL()).appendingPathComponent("flat-cool-animals/avatars/fox.webp")
        for name in ["mia", "leo", "zoe"] { try FileManager.default.copyItem(at: from, to: avatars.appendingPathComponent("\(name).webp")) }
        try Data(#"{"name": "My friends"}"#.utf8).write(to: home.appendingPathComponent("my-friends/style.json"))
        let store = AvatarStyleStore(defaults: Self.defaults(), registry: AvatarStyleRegistry(userCustomPackURL: nil, userCustomPacksDirectoryURL: home))
        let ais = (0 ..< 16).map { Self.ai($0) }
        store.know(ais)
        let hers = try #require(ais.first { store.character(for: $0.id)?.set == "my-friends" })
        #expect(["mia", "leo", "zoe"].contains(store.character(for: hers.id)?.name))
        let others = ais.filter { store.character(for: $0.id)?.set != "my-friends" }, before = others.map { store.character(for: $0.id) }
        try FileManager.default.removeItem(at: home.appendingPathComponent("my-friends"))
        store.refreshAvailableStyles()
        #expect(store.character(for: hers.id).map { $0.set != "my-friends" } == true)
        #expect(others.map { store.character(for: $0.id) } == before)
    }

    @Test func anotherStyleAndBackBringsTheOldFacesBack() {
        let store = Self.store(.illustratedCharacter)
        store.know((0 ..< 12).map { Self.ai($0) })
        let faces = (0 ..< 12).map { store.face(for: "Ai\($0)") }
        store.style = .globs
        #expect(store.face(for: "Ai3").hasPrefix("session:3"), "they have faces in the new style at once")
        store.style = .illustratedCharacter
        #expect((0 ..< 12).map { store.face(for: "Ai\($0)") } == faces)
    }

    @Test func twelveInAPictureSetAreTwelvePictures() throws {
        for style in AvatarStyleRegistry.shared.styles where style.kind == .imagePack && style.packAvatarURLs.count >= 24 {
            let faces = Self.store(style.preference).faces(of: (0 ..< 12).map { Self.ai($0) })
            let pictures = faces.values.compactMap { ImagePackAvatarRenderer.resolve(actorId: $0, definition: style)?.characterId }
            #expect(Set(pictures).count == 12, "\(style.title)")
        }
    }

    @Test(arguments: [(AvatarStylePreference?.none, "any-family"), (.illustratedCharacter, "illustrated-character")])
    func thousandsOfChatsDoNotFillTheSettings(_ style: AvatarStylePreference?, _ list: String) {
        let defaults = Self.defaults(), store = Self.store(style, defaults)
        store.know([Self.ai(0)])
        let face = store.face(for: "Ai0")
        for n in 1 ... 60 { store.know([Self.ai(0)] + (n * 10 ..< n * 10 + 10).map { Self.ai($0) }) }
        let kept = defaults.dictionary(forKey: "xdive.faces")?[list] as? [String] ?? []
        #expect(kept.count == 500 && kept.contains(face), "who is here is never forgotten")
        #expect(store.face(for: "Ai0") == face)
    }

    /// An AI may be called like a picture. The picture stays what it is.
    @Test func aPictureIsDrawnByItsNameAlone() throws {
        let before = try AvatarCharacterTests.picture("flat-cool-animals/fox")
        AvatarStyleStore.shared.know(Self.ai(1, name: "Fox"))
        #expect(AvatarStyleStore.shared.face(for: "fox").hasPrefix("session:1"))
        #expect(AvatarCharacterTests.same(before, try AvatarCharacterTests.picture("flat-cool-animals/fox")))
    }
}
