import AppKit
import Combine
import SwiftUI
import Testing
@testable import XdiveClient

/// A character at a cursor stands on its own: an edge along its outline, and no circle behind it.
@MainActor struct AvatarCutOutTests {
    /// A picture of 256 by 256 with one red block in it.
    private func picture(_ block: CGRect) throws -> CGImage {
        let paper = try #require(CGContext(data: nil, width: 256, height: 256, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                           bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        paper.setFillColor(red: 1, green: 0, blue: 0, alpha: 1)
        paper.fill(block)
        return try #require(paper.makeImage())
    }

    @Test func theEdgeRunsAlongTheOutline() throws {
        // 64 wide and 128 high, 96 from the left and 40 from the top.
        let cut = try #require(try CutOutPicture(picture(CGRect(x: 96, y: 88, width: 64, height: 128)), edge: 0.1))
        #expect(cut.box == CGRect(x: 96.0 / 256, y: 40.0 / 256, width: 64.0 / 256, height: 128.0 / 256))
        // A tenth of 128 on each side, in whole points of the picture.
        #expect(cut.shapeBox == cut.box.insetBy(dx: -13.0 / 256, dy: -13.0 / 256))
        #expect(cut.shape.width == 64 + 26 && cut.shape.height == 128 + 26)
    }

    @Test func aPictureThatFillsItsSquareHasNoOutline() throws {
        #expect(try CutOutPicture(picture(CGRect(x: 0, y: 0, width: 256, height: 256)), edge: 0.1) == nil)
        #expect(try CutOutPicture(picture(.zero), edge: 0.1) == nil)
    }

    @Test func nothingLiesBehindACharacterAndAFullPictureIsRound() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("xdive-cut-out-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let files = try [("bar", CGRect(x: 104, y: 28, width: 48, height: 200)), ("full", CGRect(x: 0, y: 0, width: 256, height: 256))].map { name, block in
            let file = folder.appendingPathComponent("\(name).png")
            try #require(NSBitmapImageRep(cgImage: picture(block)).representation(using: .png, properties: [:])).write(to: file)
            return file
        }
        let pack = AvatarStyleDefinition(id: folder.lastPathComponent, kind: .imagePack, title: "", subtitle: "", packAvatarURLs: files)
        for status in [ActorAvatarStatus.working, .needsYou] {
            // What is seen so many points from the middle of a face in a room of 22, on blue: "r", "b", or "w" for its white edge.
            func seen(_ name: String, _ spots: [(Double, Double)]) throws -> String {
                let face = LivingActorAvatar(actorId: name, size: 22, statusRing: status, definitionOverride: pack,
                                             cutOut: FaceCutOut(longest: 32, round: 28, edge: 2, colour: .white))
                    .padding(20).background(Color(.sRGB, red: 0, green: 0, blue: 1)).environment(\.livingAvatarStatic, true)
                let painter = ImageRenderer(content: face)
                painter.scale = 2
                let drawn = NSBitmapImageRep(cgImage: try #require(painter.cgImage))
                #expect(drawn.pixelsWide == 124 && drawn.pixelsHigh == 124, "it takes no more room than a face in a circle")
                return try spots.map { x, y in
                    let colour = try #require(drawn.colorAt(x: Int((31 + x) * 2), y: Int((31 + y) * 2))?.usingColorSpace(.sRGB))
                    return colour.blueComponent < 0.5 ? "r" : colour.redComponent < 0.5 ? "b" : "w"
                }.joined()
            }
            // The bar is 32 high and 7.7 wide: it reaches out of its room, and beside it is only the blue.
            #expect(try seen("bar", [(0, 0), (0, -15), (0, -17), (0, -20), (4.9, 0), (8, 0), (-8, 0), (8, 8)]) == "rrwbwbbb")
            // The full one is a circle, 28 wide.
            #expect(try seen("full", [(0, 0), (12, 0), (15, 0), (18, 0), (13, 13)]) == "rrwbb")
        }
    }

    /// You draw your character anew and save it under the same name: everybody who shows it is told, and its outline is the new one's.
    @Test func aPictureYouChangeIsDrawnAnew() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("xdive-cut-out-\(UUID().uuidString)")
        let avatars = home.appendingPathComponent("mine/avatars"), file = avatars.appendingPathComponent("mia.png")
        try FileManager.default.createDirectory(at: avatars, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        func save(_ block: CGRect) throws {
            try #require(NSBitmapImageRep(cgImage: picture(block)).representation(using: .png, properties: [:])).write(to: file)
        }
        try save(CGRect(x: 96, y: 88, width: 64, height: 128))
        let defaults = try #require(UserDefaults(suiteName: home.lastPathComponent))
        defer { defaults.removePersistentDomain(forName: home.lastPathComponent) }
        let store = AvatarStyleStore(defaults: defaults, registry: AvatarStyleRegistry(userCustomPackURL: nil, userCustomPacksDirectoryURL: home))
        let face = ResolvedImagePackAvatar(packId: "mine", characterId: "mia", imageURL: file, emoji: nil, blinkEntry: nil, overlayRendering: nil)
        var told = 0
        let listener = store.objectWillChange.sink { told += 1 }
        defer { listener.cancel() }
        #expect(ImagePackAvatarCache.shared.cutOut(face, edge: 0.1)?.box.width == 0.25)
        try save(CGRect(x: 64, y: 88, width: 128, height: 128))
        store.refreshAvailableStyles()
        #expect(told > 0 && ImagePackAvatarCache.shared.cutOut(face, edge: 0.1)?.box.width == 0.5)
    }

    /// The people of one set are the only ones we ship with something around them.
    @Test func whatWeShipIsCutOut() throws {
        let ours = try #require(AvatarStyleRegistry.bundledPacksDirectoryURL()).resolvingSymlinksInPath().path
        let sets = AvatarStyleRegistry.shared.styles.filter { set in set.packAvatarURLs.first.map { $0.resolvingSymlinksInPath().path.hasPrefix(ours) } == true }
        let round = sets.filter { set in
            set.packAvatarURLs.prefix(3).contains { ImagePackAvatarRenderer.cutOut(actorId: $0.deletingPathExtension().lastPathComponent, definition: set, edge: 0.05) == nil }
        }
        #expect(sets.count > 4 && round.map(\.id) == ["dimensional-studio"])
        #expect(ImagePackAvatarCache.shared.cutOut(ResolvedImagePackAvatar(packId: "emoji", characterId: "1f98a", imageURL: nil, emoji: "🦊", blinkEntry: nil, overlayRendering: nil),
                                                   edge: 0.05) != nil, "one the system draws, too")
    }
}
