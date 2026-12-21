import AppKit
import CoreGraphics
import Foundation
import ImageIO
import QuartzCore
import SwiftUI
import Testing
import UniformTypeIdentifiers
@testable import XdiveClient
import XdiveCore

@Suite("Stickers & Stretchy Pointing Arm")
struct StickersAndStretchyArmTests {

    @Test("Open-DATA viral sticker packs load 48 crisp alpha=0 PNGs with zero corporate slop")
    func starterCatalogLoadsTransparentPNGs() throws {
        let entries = StickerCatalog.entries
        #expect(entries.count == 48)
        let ids = Set(entries.map(\.id))
        #expect(ids.contains("y2k-chrome-3d:y2k-soap-bubble"))
        #expect(ids.contains("y2k-chrome-3d:y2k-therapist-phone"))
        #expect(ids.contains("unhinged-meme-stickers:meme-let-him-cook"))
        #expect(ids.contains("unhinged-meme-stickers:meme-skill-issue-cat"))
        #expect(!ids.contains("sticker:ship-it"))
        #expect(!ids.contains("sticker:lgtm"))
        #expect(!ids.contains("sticker:star-burst"))

        #expect(StickerCatalog.entries(forPack: StickerCatalog.y2kPackID).count == 24)
        #expect(StickerCatalog.entries(forPack: StickerCatalog.unhingedPackID).count == 24)

        for entry in entries {
            let img = try #require(StickerCatalog.image(for: entry), "Failed to load bundled image for \(entry.id)")
            #expect(img.size.width > 0 && img.size.height > 0)

            // Verify genuine alpha=0 transparency at the outer corner of each 512x512 sticker
            let cgImage = try #require(img.cgImage(forProposedRect: nil, context: nil, hints: nil))
            let rep = NSBitmapImageRep(cgImage: cgImage)
            let corner = try #require(rep.colorAt(x: 0, y: 0))
            #expect(corner.alphaComponent < 0.05, "Viral sticker \(entry.id) corner must be transparent")
        }

        // Verify canonical staged/repo tool read-data directory is resolved directly (no duplicate Resources/Stickers)
        let readDataDir = try #require(StickerCatalog.resolveReadDataDirectory())
        #expect(readDataDir.path.hasSuffix("tools/place-stickers-and-gifs-on-a-layer/read-data"))

        // Verify StretchyArmPhysicsConfig loads from the canonical tool open-DATA contract
        let cfg = StretchyArmPhysicsConfig.loadFromBundle(.module)
        #expect(cfg.elbowStiffness == 190)
        #expect(cfg.boundaryReturnStiffness == 340)
    }

    @Test("Open-DATA PointerStyleID accepts arbitrary cursor skins without closed Swift enums")
    func openDataPointerStyleIDSupportsArbitrarySkins() throws {
        let gazeSkin = try #require(PointerStyleID(rawValue: "gaze-fovea-ring"))
        #expect(gazeSkin.rawValue == "gaze-fovea-ring")
        #expect(gazeSkin.label == "Gaze Fovea Ring")
        #expect(PointerStyleID(rawValue: "   ") == nil)

        // String-literal and Codable round-trip
        let literalSkin: PointerStyleID = "gaze-glass-halo"
        let encoded = try JSONEncoder().encode(literalSkin)
        #expect(String(data: encoded, encoding: .utf8) == "\"gaze-glass-halo\"")
        let decoded = try JSONDecoder().decode(PointerStyleID.self, from: encoded)
        #expect(decoded == literalSkin)

        // Persists and bridges cleanly through UserDefaults, BuddyModel, and ScreenLayerHostController
        let defaults = UserDefaults(suiteName: "xdive.test.open-pointer.\(UUID().uuidString)")!
        gazeSkin.save(to: defaults)
        #expect(PointerStyleID.load(from: defaults) == gazeSkin)

        let model = BuddyModel(defaults: defaults)
        #expect(model.pointerStyle == gazeSkin)
        model.setPointerStyle("custom-laser-dot", persist: true)
        #expect(PointerStyleID.load(from: defaults) == PointerStyleID("custom-laser-dot"))

        let js = ScreenLayerHostController.scriptForSetPointerStyle(gazeSkin)
        #expect(js == "window.xdiveLayerBridge?.setPointerStyle(\"gaze-fovea-ring\");")
    }

    @Test("AnimatedImageFrames decodes multi-frame GIF into CAKeyframeAnimation for desktop playback")
    func animatedGifDecodesIntoCAKeyframeAnimation() throws {
        // Synthesize a valid 2-frame animated GIF in memory via ImageIO
        let data = NSMutableData()
        let dest = try #require(CGImageDestinationCreateWithData(data, UTType.gif.identifier as CFString, 2, nil))
        let gifProps = [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFLoopCount: 0]] as CFDictionary
        CGImageDestinationSetProperties(dest, gifProps)

        for color in [NSColor.systemPink, NSColor.systemCyan] {
            let rep = try #require(NSBitmapImageRep(
                bitmapDataPlanes: nil, pixelsWide: 32, pixelsHigh: 32,
                bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
            ))
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
            color.setFill()
            NSRect(x: 4, y: 4, width: 24, height: 24).fill()
            NSGraphicsContext.restoreGraphicsState()
            let cg = try #require(rep.cgImage)
            let frameProps = [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFUnclampedDelayTime: 0.12]] as CFDictionary
            CGImageDestinationAddImage(dest, cg, frameProps)
        }
        #expect(CGImageDestinationFinalize(dest))

        let decoded = try #require(AnimatedImageFrames.extract(from: data as Data))
        #expect(decoded.isAnimated)
        #expect(decoded.frames.count == 2)
        #expect(decoded.keyTimes.count == 2)
        #expect(decoded.totalDuration > 0.2)

        let anim = decoded.makeContentsAnimation()
        #expect(anim.keyPath == "contents")
        #expect((anim.values as? [CGImage])?.count == 2)
        #expect(anim.repeatCount == .infinity)
    }

    @Test("File extension validation and aspect-preserving sticker sizing")
    func extensionAndSizingRules() {
        for ext in ["png", "PNG", ".webp", "jpg", "jpeg", "gif", "svg"] {
            #expect(StickerPasteAndDropHelper.isSupportedImageExtension(ext))
        }
        for bad in ["txt", "pdf", "sh", "dmg", "exe", ""] {
            #expect(!StickerPasteAndDropHelper.isSupportedImageExtension(bad))
        }

        let wide = StickerPasteAndDropHelper.fittedStickerSize(naturalSize: CGSize(width: 800, height: 400))
        #expect(wide.width == 180)
        #expect(wide.height == 90)

        let tiny = StickerPasteAndDropHelper.fittedStickerSize(naturalSize: CGSize(width: 16, height: 16))
        #expect(tiny.width >= StickerPlacement.minEdge)
        #expect(tiny.height >= StickerPlacement.minEdge)
    }

    @Test("Drag-drop file extraction and Cmd+V pasteboard PNG extraction")
    func dragDropAndPasteboardExtraction() throws {
        let bubble = try #require(StickerCatalog.entry(idOrSlug: "y2k-chrome-3d:y2k-soap-bubble"))
        let pngData = try #require(StickerCatalog.rawImageData(for: bubble.id))

        // 1. File URL extraction (.png)
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("xdive-sticker-test-\(UUID().uuidString).png")
        try pngData.write(to: tmp)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let dropped = try #require(StickerPasteAndDropHelper.extractStickerPayload(from: tmp))
        #expect(dropped.mime == "image/png")
        #expect(dropped.dataURI.hasPrefix("data:image/png;base64,"))
        #expect(dropped.size.width >= StickerPlacement.minEdge)

        // 2. Isolated NSPasteboard extraction (never touches system clipboard)
        let pb = NSPasteboard(name: NSPasteboard.Name("xdive.test.sticker.\(UUID().uuidString)"))
        pb.clearContents()
        pb.setData(pngData, forType: .png)
        let pasted = try #require(StickerPasteAndDropHelper.extractStickerPayload(from: pb))
        #expect(pasted.mime == "image/png")
        #expect(pasted.dataURI.hasPrefix("data:image/png;base64,"))
    }

    @Test("StickerPlacement round-trips through canonical PlacedItem and emits sync payloads")
    func stickerPlacedItemRoundTripAndBridgeScripts() throws {
        let entry = try #require(StickerCatalog.entry(idOrSlug: "unhinged-meme-stickers:meme-let-him-cook"))
        let sticker = StickerPlacement(
            id: "sticker:unit-42",
            title: entry.label,
            src: entry.resolvedPlacementSrc(),
            layer: "layer:review",
            madeBy: "actor:brian",
            origin: CGPoint(x: 310, y: 220),
            size: CGSize(width: 168, height: 168),
            rotationDegrees: -4.5,
            stickerID: entry.id
        )

        let placed = sticker.toPlacedItem()
        #expect(placed.kind == "sticker")
        #expect(placed.item_id == "sticker:unit-42")
        #expect(placed.payload["transparent"] == .bool(true))
        #expect(placed.at == PlacedPoint(x: 310, y: 220))

        let decoded = try #require(StickerPlacement(placedItem: placed))
        #expect(decoded == sticker)

        let sock = sticker.toSocketPlacePayload()
        #expect(sock["op"] as? String == "place_sticker")
        #expect(sock["kind"] as? String == "sticker")
        #expect(sock["sticker_id"] as? String == "unhinged-meme-stickers:meme-let-him-cook")

        let placeScript = try #require(ScreenLayerHostController.scriptForPlaceSticker(sticker.toBridgePayload()))
        #expect(placeScript.contains("window.xdiveLayerBridge?.placeSticker("))
        #expect(placeScript.contains("sticker:unit-42"))

        let styleScript = ScreenLayerHostController.scriptForSetPointerStyle(.stretchyArm)
        #expect(styleScript == "window.xdiveLayerBridge?.setPointerStyle(\"stretchy_arm\");")
    }

    @Test("Resting screen layer panel stays 100% click-through and non-focus-stealing")
    @MainActor
    func restingClickThroughAndNoFocusSteal() {
        let display = DisplayGeometry(id: 1, x: 0, y: 0, widthPt: 1440, heightPt: 900, scale: 2)
        let panel = ScreenLayerPanel(display: display, mainHeight: 900)
        #expect(panel.ignoresMouseEvents == true)
        #expect(panel.canBecomeKey == false)
        #expect(panel.canBecomeMain == false)

        // Interactive flips on cleanly and returns to 100% click-through on exit
        panel.applyInteractiveMode(true)
        #expect(panel.ignoresMouseEvents == false)
        #expect(panel.canBecomeKey == true)
        #expect(panel.canBecomeMain == false)

        panel.applyInteractiveMode(false)
        #expect(panel.ignoresMouseEvents == true)
        #expect(panel.canBecomeKey == false)

        // Overlay empty desktop pixels remain click-through even in Stretchy Arm mode
        let capturesEmpty = OverlayController.shouldCaptureMouseEvents(
            pointer: CGPoint(x: 700, y: 450),
            visible: true,
            pillRect: CGRect(x: 640, y: 820, width: 120, height: 30),
            actorBadgeRects: [:],
            isDraggingPill: false
        )
        #expect(capturesEmpty == false)
    }

    @Test("Stretchy Pointing Arm 3-part geometry, edge anchor, and volume-preserving stretch")
    func stretchyArmThreePartGeometryAndTaper() {
        let viewport = CGRect(x: 0, y: 0, width: 1440, height: 900)
        var leftArm = StretchyArmSpringState()
        let near = leftArm.advance(target: CGPoint(x: 180, y: 360), in: viewport, dt: 1.0 / 60.0)
        #expect(near.isFinite)
        #expect(near.edge == .left)
        #expect(near.shoulder.x == viewport.minX)

        var farArm = StretchyArmSpringState()
        let far = farArm.advance(target: CGPoint(x: 1180, y: 420), in: viewport, dt: 1.0 / 60.0, preferredEdge: .left)
        #expect(far.isFinite)
        #expect(far.armLength > near.armLength)
        #expect(far.stretchRatio > near.stretchRatio)
        #expect(far.forearmWidth < near.forearmWidth)
        #expect(far.forearmWidth >= StretchyArmPhysicsConfig.default.minSleeveWidth * 0.9)
    }

    @Test("Stretchy Arm Elastic Boundary Return pulls out-of-bounds spring state back inside viewport")
    func stretchyArmElasticBoundaryReturn() {
        let viewport = CGRect(x: 0, y: 0, width: 1200, height: 800)
        var arm = StretchyArmSpringState()
        _ = arm.advance(target: CGPoint(x: 420, y: 360), in: viewport, dt: 0)

        // Inject extreme overshoot outside the viewport
        arm.elbow = CGPoint(x: -140, y: 980)
        arm.elbowVelocity = CGPoint(x: -300, y: 400)
        arm.wrist = CGPoint(x: 1380, y: -120)
        arm.wristVelocity = CGPoint(x: 250, y: -320)

        var last = arm.advance(target: CGPoint(x: 420, y: 360), in: viewport, dt: 1.0 / 60.0)
        for _ in 0..<120 {
            last = arm.advance(target: CGPoint(x: 420, y: 360), in: viewport, dt: 1.0 / 60.0)
        }
        #expect(last.isFinite)
        #expect(viewport.insetBy(dx: -8, dy: -8).contains(last.elbow))
        #expect(viewport.insetBy(dx: -8, dy: -8).contains(last.wrist))
    }

    @Test("Stretchy Arm poke impulse bounces elastically and settles cleanly")
    func stretchyArmPokeBounceAndSettle() {
        let viewport = CGRect(x: 0, y: 0, width: 1280, height: 800)
        var arm = StretchyArmSpringState()
        _ = arm.advance(target: CGPoint(x: 500, y: 400), in: viewport, dt: 0)

        arm.triggerPoke(strength: 1.0)
        #expect(arm.pokeOffset > 0)
        #expect(arm.pokeRingProgress == 0.0)

        let peak = arm.advance(target: CGPoint(x: 500, y: 400), in: viewport, dt: 1.0 / 60.0)
        #expect(peak.pokeOffset > 0)
        #expect(peak.pokeRingProgress > 0)

        var settled = peak
        for _ in 0..<150 {
            settled = arm.advance(target: CGPoint(x: 500, y: 400), in: viewport, dt: 1.0 / 60.0)
        }
        #expect(abs(settled.pokeOffset) < 0.5)
        #expect(settled.pokeRingProgress >= 0.99)
    }

    @Test("Stretchy Arm handles NaN/Inf inputs safely and treats human & AI actors uniformly")
    func stretchyArmSafetyAndUniformActorParity() {
        let viewport = CGRect(x: 0, y: 0, width: 1280, height: 800)
        var bad = StretchyArmSpringState()
        let gBad = bad.advance(
            target: CGPoint(x: CGFloat.nan, y: CGFloat.infinity),
            in: viewport,
            dt: Double.nan
        )
        #expect(gBad.isFinite)

        // Human & AI actors run the exact same solver with zero branching
        let defaults = UserDefaults(suiteName: "xdive.test.pointer.\(UUID().uuidString)")!
        let model = BuddyModel(defaults: defaults)
        model.setPointerStyle(.stretchyArm, persist: true)
        #expect(PointerStyle.load(from: defaults) == .stretchyArm)

        let human = ActorSeen(id: "actor:brian", name: "Brian", voice: nil, working_on: "Reviewing canvas", speaking: false)
        let ai = ActorSeen(id: "actor:claude", name: "Claude", voice: nil, working_on: "Polishing layout", speaking: false, provider: "anthropic")
        model.activeActors = [human, ai]
        model.connectedActorNames = ["Brian", "Claude"]
        model.actorCursorAnchors = [
            human.id: CGPoint(x: 340, y: 360),
            ai.id: CGPoint(x: 920, y: 360),
        ]
        model.triggerActorPoke(actorID: ai.id, strength: 1.0)
        model.advance(pointer: CGPoint(x: 640, y: 400), now: 100.0)
        model.advance(pointer: CGPoint(x: 640, y: 400), now: 100.016)

        #expect(model.companionArmGeometry?.isFinite == true)
        #expect(model.actorArmGeometries[human.id]?.isFinite == true)
        #expect(model.actorArmGeometries[ai.id]?.isFinite == true)
        #expect((model.actorArmGeometries[ai.id]?.pokeOffset ?? 0) > 0)
    }

    @Test("Render 2x visual proof PNG when XDIVE_RENDER_STICKER_ARM_PROOF_PATH is set")
    @MainActor
    func renderVisualProofIfRequested() throws {
        guard let outPath = ProcessInfo.processInfo.environment["XDIVE_RENDER_STICKER_ARM_PROOF_PATH"],
              !outPath.isEmpty else {
            return
        }

        let canvasSize = CGSize(width: 960, height: 560)
        let viewport = CGRect(origin: .zero, size: canvasSize)

        let e1 = try #require(StickerCatalog.entry(idOrSlug: "y2k-chrome-3d:y2k-soap-bubble"))
        let e2 = try #require(StickerCatalog.entry(idOrSlug: "y2k-chrome-3d:y2k-therapist-phone"))
        let e3 = try #require(StickerCatalog.entry(idOrSlug: "unhinged-meme-stickers:meme-let-him-cook"))
        let e4 = try #require(StickerCatalog.entry(idOrSlug: "unhinged-meme-stickers:meme-skill-issue-cat"))

        let stickers = [
            StickerPlacement(id: "s1", title: e1.label, src: e1.id, origin: CGPoint(x: 118, y: 120), size: CGSize(width: 168, height: 168), rotationDegrees: -4),
            StickerPlacement(id: "s2", title: e2.label, src: e2.id, origin: CGPoint(x: 348, y: 92), size: CGSize(width: 156, height: 156), rotationDegrees: 6),
            StickerPlacement(id: "s3", title: e3.label, src: e3.id, origin: CGPoint(x: 632, y: 108), size: CGSize(width: 168, height: 168), rotationDegrees: 3),
            StickerPlacement(id: "s4", title: e4.label, src: e4.id, origin: CGPoint(x: 176, y: 320), size: CGSize(width: 168, height: 168), rotationDegrees: -2),
        ]

        // Left arm (human actor) reaching smoothly from left edge to selected sticker
        var humanArmState = StretchyArmSpringState()
        _ = humanArmState.advance(target: CGPoint(x: 356, y: 204), in: viewport, dt: 0, preferredEdge: .left)
        for _ in 0..<24 {
            _ = humanArmState.advance(target: CGPoint(x: 356, y: 204), in: viewport, dt: 1.0 / 60.0, preferredEdge: .left)
        }
        let humanArmGeom = humanArmState.advance(target: CGPoint(x: 356, y: 204), in: viewport, dt: 1.0 / 60.0, preferredEdge: .left)

        // Right arm (AI actor) mid-poke on a live layer button with elastic bounce + ripple!
        var aiArmState = StretchyArmSpringState()
        let pokeBtnCenter = CGPoint(x: 564, y: 346)
        _ = aiArmState.advance(target: pokeBtnCenter, in: viewport, dt: 0, preferredEdge: .right)
        aiArmState.triggerPoke(strength: 1.0)
        for _ in 0..<4 {
            _ = aiArmState.advance(target: pokeBtnCenter, in: viewport, dt: 1.0 / 60.0, preferredEdge: .right)
        }
        let aiArmGeom = aiArmState.advance(target: pokeBtnCenter, in: viewport, dt: 1.0 / 60.0, preferredEdge: .right)

        let proofView = ZStack(alignment: .topLeading) {
            // Subtle dark spatial dot-grid layer backdrop so sticker alpha transparency is unmistakably visible
            Canvas { ctx, sz in
                ctx.fill(Path(CGRect(origin: .zero, size: sz)), with: .color(Color(red: 0.08, green: 0.09, blue: 0.11)))
                let step: CGFloat = 24
                var x: CGFloat = 12
                while x < sz.width {
                    var y: CGFloat = 12
                    while y < sz.height {
                        ctx.fill(Path(ellipseIn: CGRect(x: x - 1.2, y: y - 1.2, width: 2.4, height: 2.4)), with: .color(Color.white.opacity(0.14)))
                        y += step
                    }
                    x += step
                }
            }

            // Header bar showing active spatial layer + mode pills
            HStack(spacing: 10) {
                Text("xdive Spatial Layer · Transparent Stickers + Stretchy Pointing Arm")
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundStyle(Color.white.opacity(0.94))
                Spacer()
                Text("Drag PNG/WebP/JPG · ⌘V Paste")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(Color.white.opacity(0.72))
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(Capsule().fill(Color.white.opacity(0.10)))
                Text("Stretchy Arm: ON")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(Color.white)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(Capsule().fill(Theme.Palette.canopy))
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 14)

            // Mock target button being poked by the AI actor's elastic arm
            HStack(spacing: 8) {
                Image(systemName: "paperplane.fill")
                    .font(.system(size: 12, weight: .semibold))
                Text("Publish Release")
                    .font(.system(size: 13, weight: .semibold))
            }
            .foregroundStyle(Color.white)
            .padding(.horizontal, 18)
            .padding(.vertical, 11)
            .background(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(Theme.Palette.prismCobalt)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(Color.white.opacity(0.28), lineWidth: 1)
            )
            .shadow(color: Theme.Palette.prismCobalt.opacity(0.42), radius: 14, y: 5)
            .position(x: pokeBtnCenter.x - 28, y: pokeBtnCenter.y)

            // Transparent placed stickers (one selected showing dashed ring + resize + × delete handles)
            ForEach(stickers) { s in
                TransparentStickerView(
                    sticker: s,
                    selected: s.id == "s2",
                    interactive: true,
                    onResize: { _ in },
                    onDelete: {}
                )
                .position(x: s.origin.x + s.size.width * 0.5, y: s.origin.y + s.size.height * 0.5)
            }

            // 3-part Stretchy Pointing Arms: Human (left) + AI (right, mid-poke bounce!)
            StretchyPointingArmView(geometry: humanArmGeom, accent: Theme.Palette.canopy, actorLabel: "Brian")
                .frame(width: canvasSize.width, height: canvasSize.height)
            StretchyPointingArmView(geometry: aiArmGeom, accent: Theme.Palette.prismWarm, actorLabel: "Claude")
                .frame(width: canvasSize.width, height: canvasSize.height)

            // Actor pills next to fingertips
            Text("Brian · Human")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(Color.white)
                .padding(.horizontal, 9)
                .padding(.vertical, 4)
                .background(Capsule().fill(Theme.Palette.canopy.opacity(0.92)))
                .position(x: humanArmGeom.tip.x - 54, y: humanArmGeom.tip.y + 30)

            Text("Claude · AI (Poke!)")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(Color.white)
                .padding(.horizontal, 9)
                .padding(.vertical, 4)
                .background(Capsule().fill(Theme.Palette.prismWarm.opacity(0.95)))
                .position(x: aiArmGeom.tip.x + 68, y: aiArmGeom.tip.y + 30)

            // Bottom starter sticker strip preview
            VStack {
                Spacer()
                HStack(spacing: 10) {
                    Text("Starter Stickers + GIFs:")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(Color.white.opacity(0.75))
                    ForEach(StickerCatalog.entries.prefix(4) + StickerCatalog.entries.suffix(2)) { entry in
                        if let img = StickerCatalog.image(for: entry.dataURI) {
                            ZStack(alignment: .bottomTrailing) {
                                Image(nsImage: img)
                                    .resizable()
                                    .aspectRatio(contentMode: .fit)
                                    .frame(width: 34, height: 34)
                                    .padding(4)
                                    .background(RoundedRectangle(cornerRadius: 8).fill(Color.white.opacity(0.08)))
                                if entry.isAnimated {
                                    Text("GIF")
                                        .font(.system(size: 7, weight: .black))
                                        .foregroundStyle(Color.white)
                                        .padding(.horizontal, 3)
                                        .padding(.vertical, 1)
                                        .background(Capsule().fill(Theme.Palette.prismCobalt))
                                        .offset(x: 2, y: 2)
                                }
                            }
                        }
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .background(
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .fill(Color(red: 0.12, green: 0.13, blue: 0.16).opacity(0.92))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .strokeBorder(Color.white.opacity(0.14), lineWidth: 0.75)
                )
                .padding(.bottom, 16)
            }
            .frame(width: canvasSize.width, height: canvasSize.height)
        }
        .frame(width: canvasSize.width, height: canvasSize.height)
        .environment(\.colorScheme, .dark)

        let renderer = ImageRenderer(content: proofView)
        renderer.scale = 2.0
        let cgImg = try #require(renderer.cgImage)
        let rep = NSBitmapImageRep(cgImage: cgImg)
        let png = try #require(rep.representation(using: .png, properties: [:]))
        let url = URL(fileURLWithPath: outPath)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try png.write(to: url)
    }

    // MARK: - Phase 2.6: Canonical Screen Look Media Picker Tabs + Direct Sticker Manipulation Without Draw Mode

    @Test("Media picker tab bar matches canonical Screen Look segmented control metrics with zero red fill")
    @MainActor
    func mediaPickerTabBarUsesCanonicalScreenLookSegmentedControl() throws {
        typealias M = StickerGifMemePickerView.MediaPickerTabBarMetrics
        #expect(M.trackInset == 2)
        #expect(M.segmentSpacing == 2)
        #expect(M.trackHeight == 28)
        #expect(M.thumbHeight == 24)
        #expect(M.trackCornerRadius == Theme.Radius.button)
        #expect(M.thumbCornerRadius == Theme.Radius.concentricInner(outer: Theme.Radius.button, inset: 2))
        #expect(M.usesRedAccentFill == false)

        // All 4 tabs stay intact in canonical order
        #expect(StickerMediaPickerTab.allCases.map(\.title) == ["GIFs", "Memes", "Y2K 3D", "Unhinged"])

        // Verify light & dark rendering completes cleanly with TactileButtonFace selected thumb
        for scheme in [ColorScheme.light, ColorScheme.dark] {
            let picker = StickerGifMemePickerView(
                daemonBaseURL: "http://127.0.0.1:8765",
                onSelectSticker: { _ in },
                onSelectRemoteMedia: { _ in }
            )
            .frame(width: 420)
            .environment(\.colorScheme, scheme)

            let renderer = ImageRenderer(content: picker)
            renderer.scale = 1.0
            let cg = try #require(renderer.cgImage)
            #expect(cg.width > 0 && cg.height > 0)
        }
    }

    @Test("StickerOverlayWindow stays 100% click-through on empty screen while enabling direct hover/drag/delete over placed stickers without Draw Mode")
    @MainActor
    func directStickerHitTestingAndClickThroughWithoutDrawMode() throws {
        let display = DisplayGeometry(id: 1, x: 0, y: 0, widthPt: 1440, heightPt: 900, scale: 2)
        let win = StickerOverlayWindow(display: display, mainHeight: 900)
        #expect(win.ignoresMouseEvents == true)
        #expect(win.canBecomeMain == false)
        #expect(win.canBecomeKey == false)
        #expect(win.sharingType == .readOnly)
        #expect(win.level.rawValue > ScreenLayerPanel.restingLevel.rawValue)
        #expect(win.level.rawValue < ScreenLayerPanel.interactiveLevel.rawValue)

        let bottomSticker = StickerPlacement(
            id: "sticker:bottom",
            title: "Let Him Cook",
            src: "unhinged-meme-stickers:meme-let-him-cook",
            origin: CGPoint(x: 200, y: 200),
            size: CGSize(width: 168, height: 168)
        )
        let topMeme = StickerPlacement(
            id: "meme:agent-1",
            title: "Agent Meme",
            src: "http://127.0.0.1:8765/api/stickers/cache/agent-meme.gif",
            madeBy: "actor:claude",
            origin: CGPoint(x: 280, y: 240),
            size: CGSize(width: 180, height: 160),
            mime: "image/gif"
        )
        let placed = [bottomSticker, topMeme]

        // 1. Empty desktop pixels remain 100% click-through
        let hitsEmpty = StickerOverlayHitTest.shouldCaptureMouseEvents(
            pointer: CGPoint(x: 40, y: 40),
            stickers: placed,
            isDraggingOrResizing: false,
            isDrawModeActive: false
        )
        #expect(hitsEmpty == false)

        // 2. Empty sticker list is always 100% click-through
        let hitsWhenNone = StickerOverlayHitTest.shouldCaptureMouseEvents(
            pointer: CGPoint(x: 250, y: 250),
            stickers: [],
            isDraggingOrResizing: false,
            isDrawModeActive: false
        )
        #expect(hitsWhenNone == false)

        // 3. Hovering directly over an agent-placed meme captures mouse WITHOUT Draw Mode
        let hitsMemeBody = StickerOverlayHitTest.shouldCaptureMouseEvents(
            pointer: CGPoint(x: 340, y: 300),
            stickers: placed,
            isDraggingOrResizing: false,
            isDrawModeActive: false
        )
        #expect(hitsMemeBody == true)
        #expect(StickerOverlayHitTest.hitStickerID(at: CGPoint(x: 340, y: 300), stickers: placed) == "meme:agent-1")

        // 4. Hovering onto the top-right corner ✕ delete pill (slightly outside image bounds) keeps capture alive
        let cornerDeletePoint = CGPoint(x: topMeme.origin.x + topMeme.size.width + 8, y: topMeme.origin.y - 8)
        #expect(
            StickerOverlayHitTest.shouldCaptureMouseEvents(
                pointer: cornerDeletePoint,
                stickers: placed,
                isDraggingOrResizing: false,
                isDrawModeActive: false
            ) == true
        )

        // 5. Active drag never drops capture even if pointer briefly races ahead of frame
        #expect(
            StickerOverlayHitTest.shouldCaptureMouseEvents(
                pointer: CGPoint(x: 900, y: 700),
                stickers: placed,
                isDraggingOrResizing: true,
                isDrawModeActive: false
            ) == true
        )

        // 6. Full Draw Mode active yields cleanly to ScreenLayerPanel.interactiveLevel
        #expect(
            StickerOverlayHitTest.shouldCaptureMouseEvents(
                pointer: CGPoint(x: 340, y: 300),
                stickers: placed,
                isDraggingOrResizing: false,
                isDrawModeActive: true
            ) == false
        )

        // 7. Pointer capture toggles window ignoresMouseEvents cleanly
        win.applyPointerCapture(true)
        #expect(win.ignoresMouseEvents == false)
        #expect(win.canBecomeKey == true)
        #expect(win.canBecomeMain == false)

        win.applyPointerCapture(false)
        #expect(win.ignoresMouseEvents == true)
        #expect(win.canBecomeKey == false)
    }

    @Test("Direct sticker/meme removal, drag-move, resize, and agent-item sync hit canonical daemon REST endpoints")
    @MainActor
    func directStickerDeleteMoveResizeAndDaemonSync() async throws {
        var recordedRequests: [(method: String, url: String, body: [String: Any]?)] = []

        let daemonItemsPayload: [String: Any] = [
            "ok": true,
            "items": [
                [
                    "id": "meme:agent/42",
                    "kind": "meme",
                    "title": "Ship It Cat",
                    "layer_path": "/workspace/default",
                    "made_by": "actor:codex",
                    "x": 320.0,
                    "y": 190.0,
                    "width": 200.0,
                    "height": 150.0,
                    "data": [
                        "src": "http://127.0.0.1:8765/api/stickers/cache/cat.gif",
                        "mime": "image/gif",
                    ],
                ],
                [
                    "id": "note:ignore-me",
                    "kind": "note-card",
                    "title": "Text Note",
                    "x": 50.0,
                    "y": 50.0,
                    "data": ["text": "hello"],
                ],
            ],
        ]
        let daemonItemsJSON = try JSONSerialization.data(withJSONObject: daemonItemsPayload)

        let controller = StickerDirectOverlayController(
            daemonBaseURL: "http://127.0.0.1:8765",
            transport: { req in
                let parsedBody = req.httpBody.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
                recordedRequests.append((
                    method: req.httpMethod ?? "GET",
                    url: req.url?.absoluteString ?? "",
                    body: parsedBody
                ))
                if req.httpMethod == "GET" {
                    return (daemonItemsJSON, 200)
                }
                return (Data("{\"ok\":true}".utf8), 200)
            }
        )

        var locallyRemoved: [String] = []
        controller.onLocalRemove = { locallyRemoved.append($0) }

        // 1. Daemon sync picks up agent-placed meme items (and ignores non-media text notes)
        await controller.refreshFromDaemon()
        #expect(controller.stickers.count == 1)
        let synced = try #require(controller.stickers.first)
        #expect(synced.id == "meme:agent/42")
        #expect(synced.madeBy == "actor:codex")
        #expect(synced.origin == CGPoint(x: 320, y: 190))
        #expect(synced.size == CGSize(width: 200, height: 150))

        // 2. Direct drag-move updates locally and posts action=move to /api/items
        controller.moveSticker(id: "meme:agent/42", to: CGPoint(x: 410, y: 260), commitToDaemon: false)
        await controller.sendMoveToDaemon(id: "meme:agent/42", origin: CGPoint(x: 410, y: 260))
        #expect(controller.stickers.first?.origin == CGPoint(x: 410, y: 260))
        let moveReq = try #require(recordedRequests.last)
        #expect(moveReq.method == "POST")
        #expect(moveReq.url == "http://127.0.0.1:8765/api/items")
        #expect(moveReq.body?["action"] as? String == "move")
        #expect(moveReq.body?["id"] as? String == "meme:agent/42")

        // 3. Direct resize updates locally and posts action=resize to /api/items
        controller.resizeSticker(id: "meme:agent/42", to: CGSize(width: 240, height: 180), commitToDaemon: false)
        await controller.sendResizeToDaemon(id: "meme:agent/42", size: CGSize(width: 240, height: 180))
        #expect(controller.stickers.first?.size == CGSize(width: 240, height: 180))
        let resizeReq = try #require(recordedRequests.last)
        #expect(resizeReq.method == "POST")
        #expect(resizeReq.body?["action"] as? String == "resize")
        #expect(resizeReq.body?["width"] as? Double == 240)

        // 4. Clicking corner ✕ (or pressing Delete/Backspace) removes locally AND fires DELETE /api/items/:id
        controller.selectedStickerID = "meme:agent/42"
        let deleted = await controller.deleteSelectedSticker()
        #expect(deleted == true)
        #expect(controller.stickers.isEmpty)
        #expect(controller.selectedStickerID == nil)
        #expect(locallyRemoved == ["meme:agent/42"])

        let deleteReq = try #require(recordedRequests.last)
        #expect(deleteReq.method == "DELETE")
        #expect(deleteReq.url == "http://127.0.0.1:8765/api/items/meme%3Aagent%2F42")
    }
}
