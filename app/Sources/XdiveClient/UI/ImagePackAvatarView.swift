import AppKit
import CoreGraphics
import Foundation
import SwiftUI

// MARK: - Eye-Blink Overlay Open-DATA Model (`eye-blink-overlay.json`)

/// Normalized `[0, 1]` top-left-origin eye geometry and sampled matte-skin eyelid color
/// for code-driven live blinking over static portrait packs (such as `dimensional-studio`
/// or custom user packs in `~/.xdive/avatar-styles/<slug>/`).
public struct AvatarEyeOverlayRect: Codable, Hashable, Sendable, Equatable {
    public let cx: Double
    public let cy: Double
    public let rx: Double
    public let ry: Double
    public let x: Double?
    public let y: Double?
    public let width: Double?
    public let height: Double?
    public let eyelidColor: String
    public let creaseColor: String

    public init(
        cx: Double,
        cy: Double,
        rx: Double,
        ry: Double,
        x: Double? = nil,
        y: Double? = nil,
        width: Double? = nil,
        height: Double? = nil,
        eyelidColor: String,
        creaseColor: String
    ) {
        self.cx = cx
        self.cy = cy
        self.rx = rx
        self.ry = ry
        self.x = x
        self.y = y
        self.width = width
        self.height = height
        self.eyelidColor = eyelidColor
        self.creaseColor = creaseColor
    }
}

public struct AvatarBlinkOverlayAvatar: Codable, Hashable, Sendable, Equatable {
    public let file: String?
    public let backdropHex: String?
    public let accentHex: String?
    public let leftEye: AvatarEyeOverlayRect
    public let rightEye: AvatarEyeOverlayRect

    public init(
        file: String? = nil,
        backdropHex: String? = nil,
        accentHex: String? = nil,
        leftEye: AvatarEyeOverlayRect,
        rightEye: AvatarEyeOverlayRect
    ) {
        self.file = file
        self.backdropHex = backdropHex
        self.accentHex = accentHex
        self.leftEye = leftEye
        self.rightEye = rightEye
    }
}

public struct AvatarBlinkOverlayRendering: Codable, Hashable, Sendable, Equatable {
    public let method: String?
    public let lidPadScaleX: Double?
    public let lidPadScaleY: Double?
    public let closedArcStrokeRatio: Double?
    public let closedArcCurvature: Double?

    public init(
        method: String? = nil,
        lidPadScaleX: Double? = nil,
        lidPadScaleY: Double? = nil,
        closedArcStrokeRatio: Double? = nil,
        closedArcCurvature: Double? = nil
    ) {
        self.method = method
        self.lidPadScaleX = lidPadScaleX
        self.lidPadScaleY = lidPadScaleY
        self.closedArcStrokeRatio = closedArcStrokeRatio
        self.closedArcCurvature = closedArcCurvature
    }
}

public struct AvatarBlinkOverlayManifest: Codable, Hashable, Sendable, Equatable {
    public let coordinateSpace: String?
    public let overlayRendering: AvatarBlinkOverlayRendering?
    public let avatars: [String: AvatarBlinkOverlayAvatar]

    public init(
        coordinateSpace: String? = nil,
        overlayRendering: AvatarBlinkOverlayRendering? = nil,
        avatars: [String: AvatarBlinkOverlayAvatar]
    ) {
        self.coordinateSpace = coordinateSpace
        self.overlayRendering = overlayRendering
        self.avatars = avatars
    }

    /// Resolves overlay data for a character by stem (`"coordinator"`) or filename (`"coordinator.png"`).
    /// Every frame of every portrait asks, so the name is taken apart as text. A file URL would go to the disk for it.
    public func entry(for assetFileName: String) -> AvatarBlinkOverlayAvatar? {
        let lowerName = (assetFileName as NSString).lastPathComponent.lowercased()
        let stem = (lowerName as NSString).deletingPathExtension
        if let direct = avatars[stem] {
            return direct
        }
        if let directName = avatars[lowerName] {
            return directName
        }
        return avatars.values.first { ($0.file?.lowercased() ?? "") == lowerName }
    }
}

// MARK: - Thread-Safe Image & Overlay Pack Cache

/// Loads and caches portrait pack assets (`NSImage` + optional `eye-blink-overlay.json`)
/// from bundled `AvatarPacks/<slug>/` or user custom packs in `~/.xdive/avatar-styles/<slug>/`.
public final class ImagePackAvatarCache: @unchecked Sendable {
    public static let shared = ImagePackAvatarCache()

    private let lock = NSLock()
    private var imagesByPath: [String: NSImage] = [:]
    private var manifestsByPath: [String: AvatarBlinkOverlayManifest] = [:]
    private var missingManifestPaths = Set<String>()
    private var unreadableImagePaths = Set<String>()
    /// When each file in the cache was last changed, as it was when the file was read.
    private var changedByPath: [String: Date] = [:]
    /// The pictures that are cut out already, each with its edge. None: that picture fills its square.
    private var cutOuts: [String: CutOutPicture?] = [:]

    private init() {}

    /// Forgets the files that changed on disk since they were read, so an edited custom pack shows its new PNGs and
    /// every other portrait stays ready. True when a picture may look different now.
    public func forgetChangedFiles() -> Bool {
        let known = lock.withLock { changedByPath }
        let stale = known.filter { Self.lastChanged($0.key) != $0.value }.keys
        return lock.withLock {
            let isAnyNew = !stale.isEmpty || !unreadableImagePaths.isEmpty
            for path in stale {
                imagesByPath[path] = nil
                manifestsByPath[path] = nil
                changedByPath[path] = nil
            }
            missingManifestPaths.removeAll()
            unreadableImagePaths.removeAll()
            cutOuts.removeAll()
            return isAnyNew
        }
    }

    /// The character on its own, if its picture has nothing else in it. Worked out once for each edge.
    func cutOut(_ face: ResolvedImagePackAvatar, edge: CGFloat) -> CutOutPicture? {
        let key = "\(face.imageURL?.path ?? face.emoji ?? "") \(edge)"
        if let known = lock.withLock({ cutOuts[key] }) { return known }
        let picture = face.imageURL.flatMap { image(at: $0) } ?? face.emoji.map(AvatarEmoji.picture)
        let made = picture?.cgImage(forProposedRect: nil, context: nil, hints: nil).flatMap { CutOutPicture($0, edge: edge) }
        lock.withLock { cutOuts[key] = .some(made) }
        return made
    }

    private static func lastChanged(_ path: String) -> Date? {
        try? FileManager.default.attributesOfItem(atPath: path)[.modificationDate] as? Date
    }

    public func image(at url: URL) -> NSImage? {
        let key = url.path
        lock.lock()
        if let cached = imagesByPath[key] {
            lock.unlock()
            return cached
        }
        let unreadable = unreadableImagePaths.contains(key)
        lock.unlock()
        if unreadable { return nil }

        guard let changed = Self.lastChanged(key), let loaded = NSImage(contentsOf: url) else {
            _ = lock.withLock { unreadableImagePaths.insert(key) }
            return nil
        }

        lock.lock()
        imagesByPath[key] = loaded
        changedByPath[key] = changed
        lock.unlock()
        return loaded
    }

    public func blinkManifest(at url: URL?) -> AvatarBlinkOverlayManifest? {
        guard let url else { return nil }
        let key = url.path
        lock.lock()
        if let cached = manifestsByPath[key] {
            lock.unlock()
            return cached
        }
        if missingManifestPaths.contains(key) {
            lock.unlock()
            return nil
        }
        lock.unlock()

        guard let changed = Self.lastChanged(key),
              let data = try? Data(contentsOf: url),
              let decoded = try? JSONDecoder().decode(AvatarBlinkOverlayManifest.self, from: data) else {
            lock.lock()
            missingManifestPaths.insert(key)
            lock.unlock()
            return nil
        }

        lock.lock()
        manifestsByPath[key] = decoded
        changedByPath[key] = changed
        lock.unlock()
        return decoded
    }
}

// MARK: - Every emoji

/// Every emoji this computer has is a character, in a set whose `style.json` says `every_emoji`. The set's own pictures
/// are named by code point ("1f98a"); any other emoji is drawn by the system.
public enum AvatarEmoji {
    /// One emoji and nothing else.
    public static func isOne(_ text: String) -> Bool {
        guard text.count == 1, let first = text.unicodeScalars.first else { return false }
        return first.properties.isEmojiPresentation || (first.properties.isEmoji && text.unicodeScalars.count > 1)
    }

    /// The name of its picture.
    public static func key(_ emoji: String) -> String {
        emoji.unicodeScalars.filter { $0.value != 0xFE0F }.map { String(format: "%04x", $0.value) }.joined(separator: "-")
    }

    /// The emoji a picture's name stands for, or nil for a name that is not code points.
    public static func named(_ key: String) -> String? {
        var scalars = String.UnicodeScalarView()
        for hex in key.split(separator: "-") {
            guard let value = UInt32(hex, radix: 16), let scalar = Unicode.Scalar(value) else { return nil }
            scalars.append(scalar)
        }
        var text = String(scalars)
        // One that reads as text by itself needs the mark that makes it a picture.
        if scalars.count == 1, scalars.first?.properties.isEmojiPresentation == false { text += "\u{FE0F}" }
        return isOne(text) ? text : nil
    }

    /// Every one of a single code point, animals and faces first. The longer ones (flags, people with a job) are found by
    /// typing or pasting them.
    public static let all: [String] = {
        let animals: [ClosedRange<Int>] = [0x1F400...0x1F43F, 0x1F980...0x1F9AE]
        let faces: [ClosedRange<Int>] = [0x1F600...0x1F644, 0x1F910...0x1F92F, 0x1F970...0x1F97A]
        let others: [ClosedRange<Int>] = [0x2300...0x23FF, 0x2600...0x27BF, 0x2B00...0x2BFF, 0x1F000...0x1FAFF]
        var seen = Set<Int>()
        let values: [ClosedRange<Int>] = animals + faces + others
        return values.joined().compactMap { value -> String? in
            guard seen.insert(value).inserted, let scalar = Unicode.Scalar(value) else { return nil }
            let kind = scalar.properties
            // Skin tones and the letters flags are made of are parts, not characters.
            guard kind.isEmoji, !kind.isEmojiModifier, !(0x1F1E6...0x1F1FF).contains(value) else { return nil }
            return kind.isEmojiPresentation ? String(scalar) : "\(scalar)\u{FE0F}"
        }
    }()

    /// The system's own drawing of one, as a picture.
    static func picture(_ emoji: String) -> NSImage {
        NSImage(size: NSSize(width: 256, height: 256), flipped: false) { paper in
            let words = NSAttributedString(string: emoji, attributes: [.font: NSFont.systemFont(ofSize: 200)]), size = words.size()
            words.draw(at: NSPoint(x: paper.midX - size.width / 2, y: paper.midY - size.height / 2))
            return true
        }
    }

    /// What it is called, for the search: "fox face".
    public static func words(_ emoji: String) -> String {
        emoji.unicodeScalars.filter { $0.value != 0xFE0F }.compactMap { $0.properties.name }.joined(separator: " ").lowercased()
    }
}

// MARK: - Deterministic Portrait Resolution & SwiftUI Canvas Renderer

public struct ResolvedImagePackAvatar: Sendable, Equatable {
    public let packId: String
    public let characterId: String
    /// The picture's file. An emoji the set has no file for has none.
    public let imageURL: URL?
    public let emoji: String?
    public let blinkEntry: AvatarBlinkOverlayAvatar?
    public let overlayRendering: AvatarBlinkOverlayRendering?
}

public enum ImagePackAvatarRenderer {
    /// Deterministically resolves which portrait inside an image pack represents `actorId`.
    /// If `actorId` directly matches a character stem (e.g., `"coordinator"`, `"lisa"`, `"alec"`),
    /// returns that exact portrait; otherwise hashes via FNV-1a across all portraits in the pack.
    public static func resolve(
        actorId: String,
        definition: AvatarStyleDefinition,
        cache: ImagePackAvatarCache = .shared
    ) -> ResolvedImagePackAvatar? {
        // Every frame of a moving face asks. It is worked out once.
        definition.pictures.face(actorId) { workOut(actorId: actorId, definition: definition, cache: cache) }
    }

    private static func workOut(actorId: String, definition: AvatarStyleDefinition, cache: ImagePackAvatarCache) -> ResolvedImagePackAvatar? {
        let urls = definition.packAvatarURLs
        let trimmed = actorId.trimmingCharacters(in: .whitespacesAndNewlines)
        let key = trimmed.isEmpty ? "xdive" : trimmed
        // An emoji in an emoji set is itself, from the set's picture of it when there is one.
        let emoji = definition.everyEmoji && AvatarEmoji.isOne(key) ? key : nil
        let wanted = emoji.map { AvatarEmoji.key($0) } ?? key.lowercased()

        var chosenURL = definition.pictures.byName[wanted]
        if chosenURL == nil, emoji == nil, !urls.isEmpty {
            let h = LivingCharacterTraits.fnv1a32(key)
            chosenURL = urls[Int(h % UInt32(urls.count))]
        }
        guard chosenURL != nil || emoji != nil else { return nil }

        let manifest = cache.blinkManifest(at: definition.blinkOverlayURL)
        let blinkEntry = chosenURL.flatMap { manifest?.entry(for: $0.lastPathComponent) }

        return ResolvedImagePackAvatar(
            packId: definition.id,
            characterId: chosenURL?.deletingPathExtension().lastPathComponent ?? wanted,
            imageURL: chosenURL,
            emoji: emoji,
            blinkEntry: blinkEntry,
            overlayRendering: manifest?.overlayRendering
        )
    }

    /// The character on its own, if its picture is cut out already.
    static func cutOut(actorId: String, definition: AvatarStyleDefinition, edge: CGFloat) -> CutOutPicture? {
        guard definition.kind == .imagePack, let face = resolve(actorId: actorId, definition: definition) else { return nil }
        return ImagePackAvatarCache.shared.cutOut(face, edge: edge)
    }

    /// Returns up to `count` distinct representative portraits for a Settings preview card trio.
    public static func previewAvatars(
        for definition: AvatarStyleDefinition,
        preferredStems: [String] = ["lisa", "coordinator", "alec"],
        count: Int = 3
    ) -> [String] {
        func name(_ url: URL) -> String { url.deletingPathExtension().lastPathComponent }
        var picked = preferredStems.compactMap { definition.pictures.byName[$0.lowercased()].map(name) }
        for url in definition.packAvatarURLs {
            if picked.count >= count { break }
            if !picked.contains(name(url)) { picked.append(name(url)) }
        }
        return Array(picked.prefix(count))
    }

    /// Renders a circular portrait from an image pack with optional live code-driven eyelid blink overlay,
    /// subtle gaze micro-parallax, and speaking ring highlight.
    public static func drawImagePackPortrait(
        in context: inout GraphicsContext,
        size: CGSize,
        actorId: String,
        definition: AvatarStyleDefinition,
        isDark: Bool,
        look: CGPoint,
        blink: Double,
        mouthOpen: Double,
        speaking: Bool,
        suppressInternalBorder: Bool = false,
        cache: ImagePackAvatarCache = .shared
    ) {
        let side = min(size.width, size.height)
        guard side > 1 else { return }

        let resolved = resolve(actorId: actorId, definition: definition, cache: cache)
        let nsImage = resolved?.imageURL.flatMap { cache.image(at: $0) }
        guard let resolved, nsImage != nil || resolved.emoji != nil else {
            // Graceful fallback if a custom pack folder was emptied on disk after discovery.
            let fallbackTraits = GeometricActorTraits.forActor(actorId)
            GeometricAvatarView.drawShape(
                in: &context,
                size: size,
                traits: fallbackTraits,
                isDark: isDark,
                look: look,
                blink: blink,
                mouthOpen: mouthOpen,
                speaking: speaking,
                circularFrame: true,
                suppressInternalBorder: suppressInternalBorder
            )
            return
        }

        let ox = (size.width - side) * 0.5
        let oy = (size.height - side) * 0.5
        let ringInset: CGFloat = suppressInternalBorder ? 0.0 : (speaking ? side * 0.04 : side * 0.015)
        let circleRect = CGRect(
            x: ox + ringInset,
            y: oy + ringInset,
            width: side - ringInset * 2,
            height: side - ringInset * 2
        )
        let circlePath = Path(ellipseIn: circleRect)

        // Subtle speaking halo when no external statusRing owns the outer ring.
        if speaking && !suppressInternalBorder {
            let accent = resolved.blinkEntry?.accentHex.flatMap(colorFromHex)
                ?? Theme.Palette.canopy
            let haloAlpha = 0.28 + 0.26 * mouthOpen
            context.stroke(
                Path(ellipseIn: CGRect(x: ox + side * 0.012, y: oy + side * 0.012, width: side * 0.976, height: side * 0.976)),
                with: .color(accent.opacity(haloAlpha)),
                lineWidth: max(1.2, side * 0.07)
            )
        }

        // Fill clean backdrop matching the character's studio palette to avoid edge fringing on parallax.
        let backdropColor = resolved.blinkEntry?.backdropHex.flatMap(colorFromHex)
            ?? (isDark ? Color(white: 0.16) : Color(white: 0.94))
        context.fill(circlePath, with: .color(backdropColor))

        // Subtle living micro-parallax (clamped to <= 1.8% so the bust never clips awkwardly)
        // plus tiny joyful breathing bounce while speaking.
        let zoom: CGFloat = definition.pictureScale + (speaking ? CGFloat(mouthOpen) * 0.018 : 0.0)
        let drawSide = circleRect.width * zoom
        let parallaxX = CGFloat(look.x) * circleRect.width * 0.016
        let parallaxY = CGFloat(look.y) * circleRect.height * 0.012
        let imageRect = CGRect(
            x: circleRect.midX - drawSide * 0.5 + parallaxX,
            y: circleRect.midY - drawSide * 0.5 + parallaxY,
            width: drawSide,
            height: drawSide
        )

        context.drawLayer { layer in
            layer.clip(to: circlePath)
            if let nsImage {
                layer.draw(layer.resolve(Image(nsImage: nsImage)), in: imageRect)
            } else if let emoji = resolved.emoji {
                layer.draw(Text(emoji).font(.system(size: imageRect.width * 0.9)), at: CGPoint(x: imageRect.midX, y: imageRect.midY))
            }

            drawEyelids(of: resolved, in: &layer, imageRect: imageRect, blink: blink)
        }

        // Crisp subtle hairline edge when no external statusRing owns the border.
        if !suppressInternalBorder {
            context.stroke(
                circlePath,
                with: .color(isDark ? Color.white.opacity(0.14) : Color.black.opacity(0.08)),
                lineWidth: max(0.5, side * 0.018)
            )
        }
    }

    /// The live eyelids over a picture, where its `eye-blink-overlay.json` says its eyes are.
    static func drawEyelids(of face: ResolvedImagePackAvatar, in context: inout GraphicsContext, imageRect: CGRect, blink: Double) {
        let clampedBlink = LivingCharacterMotion.clamp(blink, min: 0, max: 1)
        guard clampedBlink > 0.02, let blinkEntry = face.blinkEntry else { return }
        for eye in [blinkEntry.leftEye, blinkEntry.rightEye] {
            drawEyelidOverlay(
                in: &context,
                eye: eye,
                imageRect: imageRect,
                blink: CGFloat(clampedBlink),
                padScaleX: CGFloat(face.overlayRendering?.lidPadScaleX ?? 1.18),
                padScaleY: CGFloat(face.overlayRendering?.lidPadScaleY ?? 1.12),
                strokeRatio: CGFloat(face.overlayRendering?.closedArcStrokeRatio ?? 0.18),
                curvature: CGFloat(face.overlayRendering?.closedArcCurvature ?? 0.22)
            )
        }
    }

    private static func drawEyelidOverlay(
        in context: inout GraphicsContext,
        eye: AvatarEyeOverlayRect,
        imageRect: CGRect,
        blink: CGFloat,
        padScaleX: CGFloat,
        padScaleY: CGFloat,
        strokeRatio: CGFloat,
        curvature: CGFloat
    ) {
        let cx = imageRect.minX + CGFloat(eye.cx) * imageRect.width
        let cy = imageRect.minY + CGFloat(eye.cy) * imageRect.height
        let rx = CGFloat(eye.rx) * imageRect.width * padScaleX
        let ry = CGFloat(eye.ry) * imageRect.height * padScaleY
        guard rx > 0.25, ry > 0.25 else { return }

        let ovalRect = CGRect(x: cx - rx, y: cy - ry, width: rx * 2, height: ry * 2)
        let ovalPath = Path(ellipseIn: ovalRect)
        let lidColor = colorFromHex(eye.eyelidColor) ?? Color(.sRGB, red: 0.86, green: 0.72, blue: 0.62, opacity: 1)
        let creaseColor = colorFromHex(eye.creaseColor) ?? Color(.sRGB, red: 0.26, green: 0.21, blue: 0.18, opacity: 1)

        // Top-down matte skin eyelid clip covering the glossy dark eye during blink
        context.drawLayer { eyeLayer in
            eyeLayer.clip(to: ovalPath)
            let lidHeight = ovalRect.height * min(1.05, blink * 1.05)
            let lidRect = CGRect(x: ovalRect.minX - 1, y: ovalRect.minY - 1, width: ovalRect.width + 2, height: lidHeight + 1)
            eyeLayer.fill(Path(lidRect), with: .color(lidColor))
        }

        // Gentle closed lash crease arc near peak closure
        if blink >= 0.80 {
            let arcAlpha = min(1.0, (blink - 0.80) / 0.20)
            let arcY = cy + ry * 0.15
            var crease = Path()
            crease.move(to: CGPoint(x: cx - rx * 0.82, y: arcY))
            crease.addQuadCurve(
                to: CGPoint(x: cx + rx * 0.82, y: arcY),
                control: CGPoint(x: cx, y: arcY + ry * curvature * 2.2)
            )
            let lineWidth = max(0.75, ry * strokeRatio * 1.1)
            context.stroke(
                crease,
                with: .color(creaseColor.opacity(Double(arcAlpha) * 0.92)),
                style: StrokeStyle(lineWidth: lineWidth, lineCap: .round)
            )
        }
    }

    public static func colorFromHex(_ hexString: String) -> Color? {
        let cleaned = hexString
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "#", with: "")
        guard cleaned.count == 6, let value = UInt32(cleaned, radix: 16) else {
            return nil
        }
        return Color(
            .sRGB,
            red: Double((value >> 16) & 0xFF) / 255.0,
            green: Double((value >> 8) & 0xFF) / 255.0,
            blue: Double(value & 0xFF) / 255.0,
            opacity: 1.0
        )
    }
}

// MARK: - L082 Banana-Explicit Custom Avatar Pack Creation Prompt

/// Self-contained, L082 banana-explicit prompt copied from `Settings > General > Agent avatars > Create your own characters`.
/// Guides any AI assistant end-to-end from proposing 3 personalized style directions to installing
/// a ready-to-use pack into `~/.xdive/avatar-styles/<style-slug>/` that xdive auto-discovers immediately.
public enum CustomAvatarPromptCatalog {
    public static let cardTitle = "Create your own characters"
    public static let cardSubtitle = "Make a custom pack with your AI"
    public static let buttonTitle = "Tell my AI to create your own avatars"
    public static let copiedButtonTitle = "Copied!"

    public static let prompt: String = """
    Help me create a brand-new custom agent avatar pack for my xdive app and install it directly so it shows up automatically in xdive → Settings → General → Agent avatars.

    Follow these exact steps in order:

    ### Step 1 — Inspect my context & propose 3 style ideas first (WAIT for my pick!)
    Before generating any images:
    1. Look at what you already know about me, my projects, my workspace, and my taste/interests.
    2. Propose **3 distinct, cohesive avatar style ideas** tailored to me (each with a short name, visual vibe, palette, and why it fits me).
    3. Explicitly end your proposal with: **"Pick 1, 2, or 3 — or describe any other style you'd like!"**
    4. **Stop and wait** for me to pick or describe my preferred style before generating anything.

    ### Step 2 — Visual specification for the pack (24+ cohesive portraits)
    Once I pick a style, every portrait in the pack must follow these exact rules:
    - **Count:** At least **24 distinct characters** (diverse faces, hairstyles, accessories, outfits, and distinct soft backdrop colors so every teammate is instantly recognizable at a glance).
    - **Framing & Format:** Square **1:1** bust portraits (centered face, neck, and shoulders filling the bottom edge), exported as crisp **256×256 PNG** files.
    - **Lighting & Consistency:** Identical art style, camera angle, head scale, eye height (~43% from top), and uniform soft lighting across all 24+ characters.
    - **Small-size legibility:** Bold, crisp silhouettes and facial features that stay clearly legible even at **24px–40px** circular avatar chips.
    - **Zero junk:** **Zero text, zero letters, zero numbers, zero logos, zero watermarks, zero floating props, and zero uncanny artifacts.**
    - **Optional live blinking:** If possible, also record normalized `[0, 1]` top-left-origin eye coordinates (`leftEye`, `rightEye`, `eyelidColor`, `creaseColor`) in `eye-blink-overlay.json` so xdive animates natural live eye blinks over the portraits.

    ### Step 3 — Generate the 24+ portraits (Connected tools first, clean manual fallback if none!)
    - **If you have image-generation tools, MCP servers, or API keys connected right now:** Generate all 24+ portraits directly using the image-generation tools/keys you already have connected, visually inspect every character for quality and consistency, and regenerate any weak ones.
    - **Fallback — if you do NOT have any image-generation tools or API keys connected:** Do NOT apologize or stop! Instead:
      1. Hand me the **exact copy-paste image-generation prompt(s)** (with the full locked style description, exact 1:1 framing, list of all 24+ distinct characters, and strict "zero text / zero watermarks" rules).
      2. Tell me I can paste the prompt into the **Gemini web app (`gemini.google.com`)**, **ChatGPT (`chatgpt.com`)**, **any other image-generation app or tool you know I have**, **or any other image generator you want to use**.
      3. Give me **both** easy ways to send the generated images back to you:
         - **Option 1:** Download the generated images to your **Downloads** folder (`~/Downloads`), then come back here and type **"done"** (and you will automatically scan `~/Downloads` for my newest image files).
         - **Option 2:** Right-click each image → **Copy Image**, then come back to this chat and right-click → **Paste**!

    ### Step 4 — Install directly into `~/.xdive/avatar-styles/<style-slug>/`
    Whether the images came from your connected image-generation tools, from scanning `~/Downloads`, or from images I pasted into chat:
    1. Pick a clean lowercase hyphenated slug `<style-slug>` (for example `retro-risograph`, `clay-atelier`, or `cyber-ink`).
    2. If any image is a multi-character grid/contact sheet, split and center-crop each character cleanly; resize every character to a crisp square **256×256 PNG** (24+ files).
    3. Save every portrait PNG to:
       `~/.xdive/avatar-styles/<style-slug>/avatars/<character-name>.png`
    4. Write `~/.xdive/avatar-styles/<style-slug>/style.json` with this exact JSON structure:
       ```json
       {
         "id": "<style-slug>",
         "name": "<Short Style Name>",
         "description": "<Short 3-5 word subtitle>",
         "kind": "image-pack",
         "avatars": [
           "avatars/character-01.png",
           "avatars/character-02.png"
         ],
         "blink_overlay": "eye-blink-overlay.json"
       }
       ```
       (Omit `"blink_overlay"` if you did not generate `eye-blink-overlay.json`; if you did, save it at `~/.xdive/avatar-styles/<style-slug>/eye-blink-overlay.json`.)
    5. Confirm the final count of saved PNGs and tell me to open **xdive → Settings → General → Agent avatars** — my new custom character pack will appear immediately as a selectable card with zero recompile or restart!
    """
}
