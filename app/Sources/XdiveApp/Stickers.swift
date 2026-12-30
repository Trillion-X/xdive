import AppKit
import XdiveClient
import XdiveCore

/// What you stick on your screen: a sticker or a GIF you pick, or a picture you copied.
@MainActor
extension AppState {
    /// The name your own things are made under: your profile's, so a friend's computer can tell yours from its own.
    var yourID: String {
        let slug = activeProfileName.lowercased().replacingOccurrences(of: "[^a-z0-9]+", with: "-", options: .regularExpression)
            .trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        return slug.isEmpty ? "actor:me" : "actor:\(slug)"
    }

    /// Tells the hand on the stickers where the service is, and moves the drawing panel's copy along with yours.
    func holdStickers() {
        let panel = overlay.screenLayer
        StickerDirectOverlayController.shared.configure(
            serviceBaseURL: serviceHTTPOrigin, actorID: yourID,
            isDrawModeActive: { [weak panel] in panel?.isInteractive ?? false },
            onLocalRemove: { [weak panel] in panel?.removeItem(id: $0) },
            onLocalMove: { [weak panel] in panel?.moveItem(id: $0, to: $1) },
            onLocalResize: { [weak panel] in panel?.resizeItem(id: $0, to: $1) }
        )
    }

    /// One of xDive's own.
    func stick(_ entry: StickerCatalogEntry) {
        stick(StickerPlacement(title: entry.label, src: entry.resolvedPlacementSrc(serviceOrigin: serviceHTTPOrigin), madeBy: yourID,
                               origin: spot(for: entry.size), size: entry.size, stickerID: entry.id, mime: entry.mime ?? "image/png"))
    }

    /// The picture you copied. False: there is none.
    @discardableResult
    func stickCopied(from pasteboard: NSPasteboard = .general) -> Bool {
        guard let copied = StickerPasteAndDropHelper.extractStickerPayload(from: pasteboard) else { return false }
        stick(StickerPlacement(title: copied.title, src: copied.dataURI, madeBy: yourID, origin: spot(for: copied.size), size: copied.size, mime: copied.mime))
        return true
    }

    private func stick(_ sticker: StickerPlacement) {
        show(sticker)
        let (path, send) = (controlSocketPath, controlSocketSend)
        Task { _ = try? await send(path, sticker.toSocketPlacePayload(), 4) }
    }

    private func show(_ sticker: StickerPlacement) {
        pickedStickers.insert(sticker.id)
        overlay.screenLayer.placeSticker(sticker.toBridgePayload())
        StickerDirectOverlayController.shared.upsertLocalSticker(sticker)
    }

    /// A GIF or a picture that was found. The service gets it first and says under which id, so taking it off takes it off everywhere.
    func stick(_ found: StickerSearchResult) {
        let size = found.fittedSize, origin = spot(for: size), url = found.url.isEmpty ? found.previewURL : found.url
        let (service, maker) = (serviceHTTPOrigin, yourID)
        Task { [weak self] in
            var ask = URLRequest(url: URL(string: "\(service)/api/stickers/place-url")!, timeoutInterval: 15)
            ask.httpMethod = "POST"
            ask.setValue("application/json", forHTTPHeaderField: "Content-Type")
            ask.httpBody = try? JSONSerialization.data(withJSONObject: [
                "url": url, "title": found.title, "media_kind": found.kind, "animated": found.isAnimated, "layer": ScreenLayerHostController.defaultLayerPath,
                "made_by": maker, "x": origin.x, "y": origin.y, "width": size.width, "height": size.height,
            ] as [String: Any])
            var placed: [String: Any] = [:]
            if let (data, response) = try? await URLSession.shared.data(for: ask), (response as? HTTPURLResponse)?.statusCode ?? 0 < 300 {
                placed = (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["placed"] as? [String: Any] ?? [:]
            }
            let id = (placed["item_id"] ?? placed["id"]) as? String, kept = (placed["payload"] as? [String: Any])?["src"] as? String
            var sticker = StickerPlacement(title: found.title, src: kept.flatMap { $0.isEmpty ? nil : $0 } ?? url, madeBy: maker, origin: origin, size: size,
                                           mime: found.isAnimated ? "image/gif" : "image/jpeg")
            if let id, !id.isEmpty { sticker.id = id }
            self?.show(sticker)
        }
    }

    /// Where a new one lands, in the points all screens share.
    private func spot(for size: CGSize) -> CGPoint {
        let top = CGDisplayBounds(CGMainDisplayID()).height, window = NSApp?.keyWindow
        func flipped(_ frame: NSRect) -> CGRect { CGRect(x: frame.minX, y: top - frame.maxY, width: frame.width, height: frame.height) }
        guard let screen = window?.screen ?? NSScreen.main else { return CGPoint(x: 220, y: 180) }
        return Self.spot(for: size, beside: window.map { flipped($0.frame) }, on: flipped(screen.visibleFrame),
                         taken: StickerDirectOverlayController.shared.stickers.map(\.origin))
    }

    /// Beside the window you pick it in, so you see both, and never exactly on the last one.
    nonisolated static func spot(for size: CGSize, beside window: CGRect?, on screen: CGRect, taken: [CGPoint]) -> CGPoint {
        let gap: CGFloat = 24, window = window ?? CGRect(x: screen.midX - size.width / 2, y: screen.midY - size.height / 2, width: 0, height: 0)
        var spot = CGPoint(x: window.maxX + gap, y: window.minY + gap)
        if spot.x + size.width > screen.maxX { spot.x = window.minX - gap - size.width }
        if spot.x < screen.minX { spot.x = screen.maxX - size.width - gap }
        while taken.contains(where: { hypot($0.x - spot.x, $0.y - spot.y) < gap }) { spot.y += gap * 2 }
        // At the bottom of the screen they start again a little further in.
        if spot.y + size.height > screen.maxY { spot = CGPoint(x: spot.x - gap, y: max(screen.minY, screen.maxY - size.height - gap)) }
        return spot
    }
}
