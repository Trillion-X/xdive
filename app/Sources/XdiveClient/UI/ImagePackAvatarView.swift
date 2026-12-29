import AppKit
import CoreGraphics
import Foundation
import SwiftUI
import Vision
import CoreImage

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
    public let accentHex: String?
    public let leftEye: AvatarEyeOverlayRect
    public let rightEye: AvatarEyeOverlayRect

    public init(
        file: String? = nil,
        accentHex: String? = nil,
        leftEye: AvatarEyeOverlayRect,
        rightEye: AvatarEyeOverlayRect
    ) {
        self.file = file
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
    // Evict a portrait and its outlines together. They share the original pixels.
    private final class Portrait {
        let image: NSImage
        let original: CGImage?
        var prepared: CGImage?
        var foreground: Task<CGImage?, Never>?
        var tried = false
        var rims: [CGFloat: CutOutPicture?] = [:]
        var used: UInt64 = 0
        var bytes = 0

        init(_ image: NSImage) {
            self.image = image
            original = image.cgImage(forProposedRect: nil, context: nil, hints: nil)
        }

        var cost: Int {
            func size(_ image: CGImage?) -> Int { image.map { $0.bytesPerRow * $0.height } ?? 0 }
            return rims.values.reduce(size(original) + size(prepared)) { sum, rim in
                guard let rim, rim.shape !== rim.picture else { return sum }
                return sum + size(rim.shape)
            }
        }
    }

    private var portraits: [String: Portrait] = [:]
    private let byteLimit: Int
    private var bytes = 0
    private var clock: UInt64 = 0
    private var manifestsByPath: [String: AvatarBlinkOverlayManifest] = [:]
    private var missingManifestPaths = Set<String>()
    private var unreadableImagePaths = Set<String>()
    /// When each file in the cache was last changed, as it was when the file was read.
    private var changedByPath: [String: Date] = [:]
    private static let vision = DispatchQueue(label: "xdive.portrait.foreground", qos: .utility)
    private static let ci = CIContext()

    init(byteLimit: Int = 64 * 1024 * 1024) { self.byteLimit = byteLimit }

    /// Called under the lock, only when pixels were added or replaced.
    private func weigh(_ portrait: Portrait, at key: String) {
        guard portraits[key] === portrait else { return }
        let cost = portrait.cost
        bytes += cost - portrait.bytes
        portrait.bytes = cost
        while bytes > byteLimit || portraits.count > 512 {
            guard let oldest = portraits.min(by: { $0.value.used < $1.value.used }) else { break }
            bytes -= oldest.value.bytes
            portraits[oldest.key] = nil
        }
    }

    /// Forgets the files that changed on disk since they were read, so an edited custom pack shows its new PNGs and
    /// every other portrait stays ready. True when a picture may look different now.
    public func forgetChangedFiles() -> Bool {
        let known = lock.withLock { changedByPath }
        let stale = known.filter { Self.lastChanged($0.key) != $0.value }.keys
        return lock.withLock {
            let isAnyNew = !stale.isEmpty || !unreadableImagePaths.isEmpty
            for path in stale {
                bytes -= portraits.removeValue(forKey: path)?.bytes ?? 0
                manifestsByPath[path] = nil
                changedByPath[path] = nil
            }
            missingManifestPaths.removeAll()
            unreadableImagePaths.removeAll()
            return isAnyNew
        }
    }

    /// The character on its own, if its picture has nothing else in it. Worked out once for each edge.
    func cutOut(_ face: ResolvedImagePackAvatar, edge: CGFloat) -> CutOutPicture? {
        guard let key = face.imageURL?.path ?? face.emoji,
              let portrait = portrait(at: key, emoji: face.imageURL == nil ? face.emoji : nil) else { return nil }
        let width = (edge * 64).rounded() / 64
        let (known, original) = lock.withLock { (portrait.rims[width], portrait.prepared ?? portrait.original) }
        if let known { return known }
        let made = original.flatMap { CutOutPicture($0, edge: width) }
        lock.withLock {
            guard original === (portrait.prepared ?? portrait.original) else { return }
            portrait.rims[width] = .some(made)
            weigh(portrait, at: key)
        }
        return made
    }

    /// No square flashes on screen while the Mac separates a subject from its background.
    func prepare(_ url: URL) async {
        let key = url.path
        guard let portrait = portrait(at: key), let original = portrait.original else { return }
        let job: Task<CGImage?, Never>? = lock.withLock {
            if portrait.tried { return portrait.foreground }
            portrait.tried = true
            let task = Task<CGImage?, Never> {
                await withCheckedContinuation { answer in
                    Self.vision.async { answer.resume(returning: Self.foreground(original)) }
                }
            }
            portrait.foreground = task
            return task
        }
        guard let job else { return }
        let ready = await job.value
        lock.withLock {
            guard portrait.foreground != nil else { return }
            portrait.foreground = nil
            guard let ready else { return }
            portrait.prepared = ready
            portrait.rims.removeAll()
            weigh(portrait, at: key)
        }
    }

    private static func foreground(_ image: CGImage) -> CGImage? {
        let request = VNGenerateForegroundInstanceMaskRequest()
        let handler = VNImageRequestHandler(cgImage: image, options: [:])
        if let _ = try? handler.perform([request]), let result = request.results?.first, !result.allInstances.isEmpty,
           let mask = try? result.generateMaskedImage(ofInstances: result.allInstances, from: handler, croppedToInstancesExtent: false) {
            let pixels = CIImage(cvPixelBuffer: mask)
            if let subject = ci.createCGImage(pixels, from: pixels.extent), CutOutPicture(subject, edge: 0) != nil { return subject }
        }
        let w = image.width, h = image.height, r = CGFloat(min(w, h)) * 0.13
        guard let canvas = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                                     space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        let bounds = CGRect(x: 0, y: 0, width: w, height: h)
        canvas.addPath(CGPath(roundedRect: bounds, cornerWidth: r, cornerHeight: r, transform: nil))
        canvas.clip()
        canvas.draw(image, in: bounds)
        return canvas.makeImage()
    }

    private static func lastChanged(_ path: String) -> Date? {
        try? FileManager.default.attributesOfItem(atPath: path)[.modificationDate] as? Date
    }

    public func image(at url: URL) -> NSImage? {
        portrait(at: url.path)?.image
    }

    private func portrait(at key: String, emoji: String? = nil) -> Portrait? {
        let (cached, unreadable) = lock.withLock {
            clock &+= 1
            let known = portraits[key]
            known?.used = clock
            return (known, unreadableImagePaths.contains(key))
        }
        if cached != nil || unreadable { return cached }

        let changed = emoji == nil ? Self.lastChanged(key) : nil
        guard let image = emoji.map(AvatarEmoji.picture) ?? NSImage(contentsOfFile: key) else {
            _ = lock.withLock { unreadableImagePaths.insert(key) }
            return nil
        }
        let loaded = Portrait(image)
        return lock.withLock {
            if let known = portraits[key] { return known }
            loaded.used = clock
            portraits[key] = loaded
            changedByPath[key] = changed
            weigh(loaded, at: key)
            return loaded
        }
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

/// Self-contained, L082 banana-explicit prompt copied from `Settings > "General and colors" > Faces > Create your own characters`.
/// Guides any AI assistant end-to-end from proposing 3 personalized style directions to installing
/// a ready-to-use pack into `~/.xdive/avatar-styles/<style-slug>/` that xdive auto-discovers immediately.
public enum CustomAvatarPromptCatalog {
    public static let cardTitle = "Create your own characters"
    public static let cardSubtitle = "Make a custom pack with your AI"
    public static let buttonTitle = "Tell my AI to create your own avatars"
    public static let copiedButtonTitle = "Copied!"

    public static let prompt: String = """
    Help me create a brand-new custom agent avatar pack for my xdive app and install it directly so it shows up automatically in xdive → Settings → "General and colors" → Faces.

    Follow these exact steps in order:

    ### Step 1 — Inspect my context & propose 3 style ideas first (WAIT for my pick!)
    Before generating any images:
    1. Look at what you already know about me, my projects, my workspace, and my taste/interests.
    2. Propose **3 distinct, cohesive avatar style ideas** tailored to me (each with a short name, visual vibe, palette, and why it fits me).
    3. Explicitly end your proposal with: **"Pick 1, 2, or 3 — or describe any other style you'd like!"**
    4. **Stop and wait** for me to pick or describe my preferred style before generating anything.

    ### Step 2 — Visual specification for the pack (24+ cohesive portraits)
    Once I pick a style, every portrait in the pack must follow these exact rules:
    - **Count:** At least **24 distinct characters** (diverse faces, hairstyles, accessories, and outfits so every teammate is instantly recognizable at a glance).
    - **Framing & Format:** Square **1:1** bust portraits on **transparent backgrounds**. Keep the whole silhouette visible, including hair, ears and shoulders. Leave clear space at the sides and export as crisp **256×256 PNG** files.
    - **Lighting & Consistency:** Identical art style, camera angle, head scale, eye height (~43% from top), and uniform soft lighting across all 24+ characters.
    - **Small-size legibility:** Bold, crisp silhouettes and facial features that stay clearly legible even at **24px–40px**.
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
    5. Confirm the final count of saved PNGs and tell me to open **xdive → Settings → "General and colors" → Faces** — my new custom character pack will appear immediately as a selectable card with zero recompile or restart!
    """
}
