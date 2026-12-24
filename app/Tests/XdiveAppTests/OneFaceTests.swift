import Foundation
import Testing
import XdiveClient
import XdiveCore
@testable import XdiveApp

/// Every AI has one face: the same wherever it is drawn, after it connects anew, whoever else comes, and tomorrow.
@MainActor @Suite struct OneFaceTests {
    static func defaults() -> UserDefaults { UserDefaults(suiteName: "faces-\(UUID().uuidString)")! }

    static func store(_ style: AvatarStylePreference, _ defaults: UserDefaults? = nil) -> AvatarStyleStore {
        let store = AvatarStyleStore(defaults: defaults ?? Self.defaults(), registry: .shared)
        store.style = style
        return store
    }

    static func ai(_ n: Int, connection: Int = 1, name: String? = nil) -> ActorSeen {
        ActorSeen(id: "mcp_\(connection)_\(n)", name: name ?? "Ai\(n)", voice: nil, working_on: nil, speaking: false, provider: "anthropic", canonicalKey: "session:\(n)")
    }

    static let styles: [AvatarStylePreference] = [.illustratedCharacter, .vrm, .globs, .agentShape, .dimensionalStudio]

    @Test(arguments: styles)
    func itStaysTheSame(_ style: AvatarStylePreference) {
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

    @Test func thousandsOfChatsDoNotFillTheSettings() {
        let defaults = Self.defaults(), store = Self.store(.illustratedCharacter, defaults)
        store.know([Self.ai(0)])
        let face = store.face(for: "Ai0")
        for n in 1 ... 60 { store.know([Self.ai(0)] + (n * 10 ..< n * 10 + 10).map { Self.ai($0) }) }
        let kept = defaults.dictionary(forKey: "xdive.faces")?["illustrated-character"] as? [String] ?? []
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
