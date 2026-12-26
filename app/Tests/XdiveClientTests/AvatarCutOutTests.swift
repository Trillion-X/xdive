import AppKit
import Combine
import SwiftUI
import ScreenLookMacChrome
import Testing
@testable import XdiveClient

/// A character at a cursor stands on its own: an edge along its outline, and no circle behind it.
@MainActor struct AvatarCutOutTests {
    /// A picture of 256 by 256 with one red block in it.
    private func picture(_ block: CGRect, red: CGFloat = 1) throws -> CGImage {
        let paper = try #require(CGContext(data: nil, width: 256, height: 256, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                           bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        paper.setFillColor(red: red, green: 0, blue: 0, alpha: 1)
        paper.fill(block)
        return try #require(paper.makeImage())
    }

    @Test func theSameRimCanBeLostOnOneGroundAndClearOnAnother() throws {
        let box = CGRect(x: 32, y: 32, width: 180, height: 180)
        let black = try #require(try CutOutPicture(picture(box, red: 0), edge: 0))
        let red = try #require(try CutOutPicture(picture(box), edge: 0))
        #expect(black.needsEdge(dark: true) && !black.needsEdge(dark: false))
        #expect(!red.needsEdge(dark: true) && !red.needsEdge(dark: false))
    }

    @Test func aFineLightEdgeSeparatesDarkHairFromTheDesk() throws {
        for size: CGFloat in [20, 28] {
            let face = LivingActorAvatar(actorId: "character-1-pose", size: size, lookOverride: .zero, styleOverride: .illustratedCharacter)
            let pixels = try Self.pixels(face.padding(3).background(Color(white: 0.1)), .dark)
            let side = Int(size + 6) * 2
            // Look in from the desk. A line of light comes before the dark ink.
            var lit = 0
            for x in side/4 ..< 3*side/4 {
                let column = (0 ..< side/2).map { Int(pixels[4 * ($0 * side + x) + 1]) }
                if let first = column.firstIndex(where: { $0 > 65 }), column[first] > 65,
                   column[first...].prefix(4).max()! > 188 { lit += 1 }
            }
            #expect(lit > side / 4, "lit columns: \(lit) at \(size)")
        }
    }

    @Test func speechChangesTheOutlineEvenWhenTheMouthStaysStill() throws {
        func area(_ status: ActorAvatarStatus, _ level: Double, reduced: Bool = false) throws -> Int {
            let face = LivingActorAvatar(actorId: "character-1-pose", size: 28, speechLevel: level, status: status,
                                         lookOverride: .zero, mouthOverride: 0, styleOverride: .illustratedCharacter)
            let rgba = try Self.pixels(face.padding(5).environment(\._accessibilityReduceMotion, reduced), .dark)
            return stride(from: 0, to: rgba.count, by: 4).filter { rgba[$0+2] < 210 }.count
        }
        let quiet = try area(.speaking, 0), loud = try area(.speaking, 1)
        #expect(loud > quiet + 160)
        #expect(try area(.needsYou, 0) == area(.needsYou, 1))
        #expect(try area(.speaking, 0, reduced: true) == area(.speaking, 1, reduced: true))
        #expect(try abs(area(.needsYou, 1, reduced: true) - area(.speaking, 1, reduced: true)) > 60)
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

    @Test func nothingLiesBehindACharacterAndAnEmptySceneHasSoftCorners() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("xdive-cut-out-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let files = try [("bar", CGRect(x: 104, y: 28, width: 48, height: 200)), ("full", CGRect(x: 0, y: 0, width: 256, height: 256))].map { name, block in
            let file = folder.appendingPathComponent("\(name).png")
            try #require(NSBitmapImageRep(cgImage: picture(block)).representation(using: .png, properties: [:])).write(to: file)
            return file
        }
        // Two tiny PNG files, but only one decoded 256 × 256 portrait fits.
        let cache = ImagePackAvatarCache(byteLimit: 320 * 1024)
        let first = try #require(cache.image(at: files[0]))
        #expect(cache.image(at: files[0]) === first)
        _ = try #require(cache.image(at: files[1]))
        #expect(cache.image(at: files[0]) !== first)
        let pack = AvatarStyleDefinition(id: folder.lastPathComponent, kind: .imagePack, title: "", subtitle: "", packAvatarURLs: files)
        let full = try #require(ImagePackAvatarRenderer.resolve(actorId: "full", definition: pack))
        #expect(ImagePackAvatarCache.shared.cutOut(full, edge: 0) == nil)
        await ImagePackAvatarCache.shared.prepare(files[1])
        let status = ActorAvatarStatus.working
        // What is seen so many points from the middle of a face in a room of 22, on blue: "r", "b", or "w" for its white edge.
        func seen(_ name: String, _ spots: [(Double, Double)]) throws -> String {
            let face = LivingActorAvatar(actorId: name, size: 22, status: status, lookOverride: .zero, definitionOverride: pack,
                                         cutOut: FaceCutOut(longest: 32, edge: 2, colour: .white))
                .padding(20).background(Color(.sRGB, red: 0, green: 0, blue: 1)).environment(\.livingAvatarStatic, true)
            let painter = ImageRenderer(content: face)
            painter.scale = 2
            let drawn = NSBitmapImageRep(cgImage: try #require(painter.cgImage))
            #expect(drawn.pixelsWide == 124 && drawn.pixelsHigh == 124, "the chosen size stays the same")
            return try spots.map { x, y in
                let colour = try #require(drawn.colorAt(x: Int((31 + x) * 2), y: Int((31 + y) * 2))?.usingColorSpace(.sRGB))
                return colour.blueComponent < 0.5 ? "r" : colour.redComponent < 0.5 ? "b" : "w"
            }.joined()
        }
        // The bar is 32 high and 7.7 wide: it reaches out of its room, and beside it is only the blue.
        #expect(try seen("bar", [(0, 0), (0, -15), (0, -17), (0, -20), (4.9, 0), (8, 0), (-8, 0), (8, 8)]) == "rrwbwbbb")
        // The straight right edge of the bar stays solid, with a separate question mark at the top right.
        let waiting = LivingActorAvatar(actorId: "bar", size: 28, status: .needsYou, lookOverride: .zero, definitionOverride: pack)
        for reduced in [true, false] {
            let pixels = try Self.pixels(waiting.padding(6).environment(\._accessibilityReduceMotion, reduced), .dark)
            func orange(_ x: Int, _ y: Int) -> Bool {
                let i = (y * 80 + x) * 4
                return pixels[i] > 200 && pixels[i + 1] > 52 && pixels[i + 2] < 155
            }
            #expect((16..<64).allSatisfy { orange(48, $0) })
            let mark = (4..<36).map { y in (56..<78).filter { x in orange(x, y) }.count }
            #expect(mark.reduce(0, +) > 35)
            #expect(mark.split(separator: 0).count == 2, "The hook and its dot are distinct")
        }
        // A solid field has no subject. Near the diagonal the whole picture is still there.
        #expect(try seen("full", [(0, 0), (13, 13), (16.8, 0), (19, 0), (18, 18)]) == "rrwbb")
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
        let rim = try #require(ImagePackAvatarCache.shared.cutOut(face, edge: 0.0625))
        #expect(ImagePackAvatarCache.shared.cutOut(face, edge: 0.06251) === rim)
        #expect(ImagePackAvatarCache.shared.cutOut(face, edge: 0.1) !== rim)
        try save(CGRect(x: 64, y: 88, width: 128, height: 128))
        store.refreshAvailableStyles()
        #expect(told > 0 && ImagePackAvatarCache.shared.cutOut(face, edge: 0.1)?.box.width == 0.5)
    }

    nonisolated static let packs: [AvatarStyleDefinition] = {
        guard let ours = AvatarStyleRegistry.bundledPacksDirectoryURL()?.resolvingSymlinksInPath().path else { return [] }
        return AvatarStyleRegistry(userCustomPackURL: nil, userCustomPacksDirectoryURL: nil).styles.filter { set in
            set.packAvatarURLs.first.map { $0.resolvingSymlinksInPath().path.hasPrefix(ours + "/") } == true
        }
    }()

    nonisolated static let drawings: [AvatarStyleDefinition] = [AvatarStyleKind.illustratedCharacter, .globs, .generated, .custom("custom"), .vrm].map {
        AvatarStyleDefinition(id: $0.rawValue, kind: $0, title: $0.rawValue, subtitle: "")
    }

    // A separate case for each set. The emoji set is big enough to need several.
    nonisolated static var batches: [String] {
        (packs + drawings).flatMap { set in
            stride(from: 0, to: max(1, set.packAvatarURLs.count), by: 24).map { "\(set.id)/\($0)" }
        }
    }

    private func representatives(_ kind: AvatarStyleKind) -> [String] {
        let count: Int
        switch kind {
        case .illustratedCharacter: count = LivingCharacterTraits.HeadShape.allCases.count * LivingCharacterTraits.Topper.allCases.count
        case .globs: count = GlobCharacterKind.allCases.count
        case .vrm: count = VrmActorTraits.HairStyle.allCases.count * VrmActorTraits.Accessory.allCases.count
        default: count = AgentShapeCatalog.shared.shapes.count
        }
        var seen = Set<String>(), names = [String]()
        for i in 0..<2048 {
            let name = "character-\(i)-pose"
            let key: String
            switch kind {
            case .illustratedCharacter:
                let t = LivingCharacterTraits.forActor(name)
                key = "\(t.head) \(t.topper)"
            case .globs: key = GlobCharacterTraits.forActor(name).kind.rawValue
            case .vrm:
                let t = VrmActorTraits.forActor(name)
                key = "\(t.hairStyle) \(t.accessory)"
            default: key = GeometricActorTraits.forActor(name).shape.id
            }
            if seen.insert(key).inserted { names.append(name) }
            if names.count == count { break }
        }
        #expect(names.count == count)
        return names
    }

    static let ground = Color(.sRGB, red: 1, green: 0, blue: 1)
    static func pixels(_ view: some View, _ scheme: ColorScheme) throws -> [UInt8] {
        let renderer = ImageRenderer(content: view.background(ground).environment(\.livingAvatarStatic, true).environment(\.colorScheme, scheme))
        renderer.scale = 2
        let image = try #require(renderer.cgImage)
        let canvas = try #require(CGContext(data: nil, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: image.width * 4,
                                            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        canvas.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        let bytes = try #require(canvas.data?.assumingMemoryBound(to: UInt8.self))
        return Array(UnsafeBufferPointer(start: bytes, count: image.width * image.height * 4))
    }

    /// Sample the four corners and three radii through the old stroke. A ball is allowed
    /// to be round. Only samples clear of the source silhouette and its edge count.
    private static let probes: [Int] = {
        var points = [8 * 80 + 8, 8 * 80 + 71, 71 * 80 + 8, 71 * 80 + 71]
        for angle in 0..<144 {
            let theta = Double(angle) * .pi / 72
            for radius in [27.0, 30, 32] {
                points.append(Int(40 + radius * sin(theta)) * 80 + Int(40 + radius * cos(theta)))
            }
        }
        return points
    }()

    private func check(_ pixels: [UInt8], against raw: CutOutPicture, longest: CGFloat, asking: Bool = false) throws -> (tested: Int, wrong: Int) {
        let paper = try #require(CGContext(data: nil, width: 80, height: 80, bitsPerComponent: 8, bytesPerRow: 80,
                                           space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.alphaOnly.rawValue))
        let side = 2 * longest / max(raw.box.width, raw.box.height)
        let x = 40 - raw.box.midX * side, y = 40 - raw.box.midY * side
        paper.draw(raw.picture, in: CGRect(x: x, y: 80 - y - side, width: side, height: side))
        if raw.shapeBox != raw.box {
            let box = raw.shapeBox
            paper.draw(raw.shape, in: CGRect(x: x + box.minX * side, y: 80 - y - box.maxY * side, width: box.width * side, height: box.height * side))
        }
        if asking {
            // Only the glyph and its contrasting rim may extend beyond the cut-out.
            paper.translateBy(x: 0, y: 80)
            paper.scaleBy(x: 2, y: -2)
            paper.addPath(LivingActorAvatar.questionMark(longest: longest, size: 40).cgPath)
            paper.setLineWidth(max(2, longest * 0.08))
            paper.drawPath(using: .fillStroke)
        }
        let alpha = try #require(paper.data?.assumingMemoryBound(to: UInt8.self))
        guard pixels.count == 80 * 80 * 4 else { throw CocoaError(.fileReadCorruptFile) }
        var tested = 0, wrong = 0
        for i in Self.probes where alpha[i] < 4 {
            // Allow a pixel for antialiasing differences between Core Graphics and SwiftUI.
            guard alpha[i-1] < 12, alpha[i+1] < 12, alpha[i-80] < 12, alpha[i+80] < 12 else { continue }
            tested += 1
            if pixels[4*i] < 228 || pixels[4*i+1] > 27 || pixels[4*i+2] < 228 { wrong += 1 }
        }
        return (tested, wrong)
    }

    @Test(.serialized, arguments: batches)
    func whatWeShipIsCutOut(_ batch: String) async throws {
        let parts = batch.split(separator: "/")
        let set = try #require((Self.packs + Self.drawings).first { $0.id == parts[0] })
        let files = set.packAvatarURLs.dropFirst(Int(parts[1])!).prefix(24)
        let names = set.kind == .imagePack ? files.map { $0.deletingPathExtension().lastPathComponent } : representatives(set.kind)
        #expect(!names.isEmpty)
        for name in names {
            // The live animation tests also need the main thread between pictures.
            await Task.yield()
            for scheme in [ColorScheme.light, .dark] {
                for status in [nil, .working, .needsYou, .speaking] as [ActorAvatarStatus?] {
                    try autoreleasepool {
                        let face = LivingActorAvatar(actorId: name, size: 32, status: status, lookOverride: .zero, mouthOverride: 0,
                                                     styleOverride: set.preference, definitionOverride: set)
                        let calls = status == .needsYou || status == .speaking
                        #expect((face.cutOut.edge > 0) == calls)
                        let edge = face.cutOut.edge / 32
                        let source: CutOutPicture
                        if set.kind == .imagePack {
                            let file = try #require(ImagePackAvatarRenderer.resolve(actorId: name, definition: set))
                            #expect(file.characterId == name)
                            source = try #require(ImagePackAvatarCache.shared.cutOut(file, edge: edge), "\(set.id)/\(name)")
                        } else {
                            source = try #require(face.drawing(set.kind, name: name).outline(dark: scheme == .dark, edge: edge))
                            #expect(source.box.minX > 0 && source.box.maxX < 1 && source.box.minY > 0 && source.box.maxY < 1)
                        }
                        let visible = !calls && source.needsEdge(dark: scheme == .dark)
                            ? try #require(CutOutPicture(source.picture, edge: 1.0 / 32)) : source
                        let pixels = try Self.pixels(face.padding(4), scheme)
                        let result = try check(pixels, against: visible, longest: 32, asking: status == .needsYou)
                        #expect(result.wrong == 0, "\(batch) \(name) \(scheme) \(String(describing: status)) — \(result.wrong) of \(result.tested)")
                        if result.tested < 40 {
                            // Expose even a disc entirely hidden by a ball at normal size.
                            let small = LivingActorAvatar(actorId: name, size: 32, status: status, lookOverride: .zero, mouthOverride: 0,
                                styleOverride: set.preference, definitionOverride: set, cutOut: FaceCutOut(longest: 22, edge: edge * 22))
                            let more = try check(Self.pixels(small.padding(4), scheme), against: visible, longest: 22, asking: status == .needsYou)
                            #expect(more.tested > 100 && more.wrong == 0)
                        }
                        #expect(stride(from: 0, to: pixels.count, by: 4).contains { pixels[$0] < 195 || pixels[$0+1] > 60 || pixels[$0+2] < 195 })
                    }
                }
            }
        }
    }

    @Test func puttingACircleBackFailsTheSameCheck() throws {
        let face = LivingActorAvatar(actorId: "test", size: 32, lookOverride: .zero, styleOverride: .illustratedCharacter)
        let raw = try #require(face.drawing(.illustratedCharacter, name: "test").outline(dark: false, edge: 0))
        let disc = try Self.pixels(face.background(Circle().fill(.white)).padding(4), .light)
        let ring = try Self.pixels(face.overlay(Circle().strokeBorder(.blue, lineWidth: 1)).padding(4), .light)
        #expect(try check(disc, against: raw, longest: 32).wrong > 30)
        #expect(try check(ring, against: raw, longest: 32).wrong > 30)
    }

    @Test func setsAndSystemEmojiArePresent() throws {
        #expect(Self.packs.count > 4)
        #expect(ImagePackAvatarCache.shared.cutOut(ResolvedImagePackAvatar(packId: "emoji", characterId: "1f98a", imageURL: nil,
            emoji: "🦊", blinkEntry: nil, overlayRendering: nil), edge: 0.05) != nil)
    }
}

extension AvatarCutOutTests {
    @Test func characterSheet() throws {
        guard let folder = ProcessInfo.processInfo.environment["XDIVE_SHOTS"] else { return }
        let sets = Self.packs + Self.drawings
        let sheet = HStack(spacing: 0) {
            ForEach([ColorScheme.light, .dark], id: \.self) { scheme in
                VStack(alignment: .leading, spacing: 12) {
                    HStack(spacing: 12) {
                        Text(scheme == .dark ? "Dark" : "Light").frame(width: 168, alignment: .leading)
                        ForEach(["Rest", "Needs you", "Speaking"], id: \.self) { Text($0).frame(width: 84) }
                    }.font(.headline)
                    ForEach(sets) { set in
                        let names = set.kind == .imagePack ? ImagePackAvatarRenderer.previewAvatars(for: set, count: 2) : ["character-1-pose", "character-9-pose"]
                        HStack(spacing: 12) {
                            Text(set.id).frame(width: 168, alignment: .leading)
                            ForEach([ActorAvatarStatus.idle, .needsYou, .speaking], id: \.self) { status in
                                HStack(spacing: 10) {
                                    ForEach(names, id: \.self) { name in
                                        LivingActorAvatar(actorId: name, size: 32, status: status == .idle ? nil : status,
                                                          styleOverride: set.preference, definitionOverride: set)
                                    }
                                }.frame(width: 84, height: 40)
                            }
                        }
                    }
                }
                .padding(24)
                .foregroundStyle(scheme == .light ? Color.black : .white)
                .background(Color(white: scheme == .light ? 0.97 : 0.10))
                .environment(\.colorScheme, scheme)
            }
        }.environment(\.livingAvatarStatic, true)
        try save(sheet, in: folder, as: "character-sets")
    }

    @Test func motionStrips() throws {
        guard let folder = ProcessInfo.processInfo.environment["XDIVE_SHOTS"] else { return }
        let levels = [0.0, 0.35, 0.8, 1, 0.5, 0.15, 0.7, 0]
        let times = [0.0, 110, 205, 320, 450, 570, 620, 870]
        for scheme in [ColorScheme.light, .dark] {
            let dark = scheme == .dark
            for size: CGFloat in [28, 56] {
                for speaks in [true, false] {
                    let row = HStack(spacing: 0) {
                        ForEach(0..<8, id: \.self) { i in
                            let level = levels[i]
                            LivingActorAvatar(actorId: "character-1-pose", size: size, speechLevel: level,
                                status: speaks ? .speaking : .needsYou, lookOverride: .zero, blinkOverride: 0,
                                mouthOverride: speaks ? level : 0, styleOverride: .illustratedCharacter)
                                .plays(speaks ? nil : QuestionMotion.call(id: "ask", work: nil))
                                .environment(\.motionMoment, times[i])
                                .frame(width: size * 1.6, height: size * 2.2, alignment: .bottom)
                                .padding(.bottom, size * 0.3)
                        }
                    }
                    .background(Color(white: dark ? 0.10 : 0.97))
                    .environment(\.livingAvatarStatic, true)
                    .environment(\._accessibilityReduceMotion, false)
                    .environment(\.colorScheme, scheme)
                    let name = (speaks ? "speaking" : "asking") + "-\(Int(size))-" + (dark ? "dark" : "light")
                    try save(row, in: folder, as: name, scale: 1)
                }
            }
        }
    }

    private func save(_ sheet: some View, in folder: String, as name: String, scale: CGFloat = 2) throws {
        let renderer = ImageRenderer(content: sheet)
        renderer.scale = scale
        let image = try #require(renderer.cgImage)
        let png = try #require(NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]))
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        try png.write(to: URL(fileURLWithPath: folder).appendingPathComponent(name + ".png"))
    }
}
