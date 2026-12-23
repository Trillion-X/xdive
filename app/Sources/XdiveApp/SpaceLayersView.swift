import AppKit
import SwiftUI
import TrillionScreens
import XdiveClient
import XdiveCore

// MARK: - Domain Model (Every actor is one uniform concept; actorKind is a recorded fact only)

struct SpaceLayerRow: Identifiable, Equatable, Sendable {
    var id: String
    var title: String
    var actorID: String
    var actorName: String
    var actorKind: String
    var provider: String?
    var parentLayerID: String?
    var depth: Int
    var visible: Bool
    var itemCount: Int
    var order: Int
}

// MARK: - Live Controller (V80-2 Space Layers RPC)

@MainActor
final class SpaceLayersController: ObservableObject {
    typealias Transport = (_ payload: [String: Any]) async throws -> [String: Any]

    @Published var layers: [SpaceLayerRow] = []
    @Published var activeLayerID: String?
    @Published var soloLayerID: String?
    @Published var spaceID: String = "space:workspace"
    @Published var isLoading: Bool = false
    @Published var isOffline: Bool = false
    @Published var statusNote: String?
    @Published var isAddingLayer: Bool = false
    @Published var draftTitle: String = ""
    @Published var draftParentID: String?

    private weak var appState: AppState?
    private let customTransport: Transport?
    private var grantEnsured = false
    private var hiddenForSolo: Set<String> = []

    init(appState: AppState? = nil, transport: Transport? = nil) {
        self.appState = appState
        self.customTransport = transport
        if let appState {
            self.activeLayerID = appState.activeSpaceLayerID
            ensureDirectStickerOverlayActive()
        }
    }

    /// Ensures the transparent direct-manipulation `StickerOverlayWindow` is active so users can hover,
    /// drag-move, resize, or click `✕` on any placed sticker/meme WITHOUT entering Draw Mode.
    func ensureDirectStickerOverlayActive() {
        guard let appState else { return }
        let direct = StickerDirectOverlayController.shared
        direct.configure(
            daemonBaseURL: appState.daemonHTTPOrigin,
            actorID: localActorID,
            isDrawModeActive: { [weak appState] in
                appState?.overlay.screenLayer.isInteractive ?? false
            },
            onLocalRemove: { [weak appState] itemID in
                appState?.overlay.screenLayer.removeItem(id: itemID)
            },
            onLocalMove: { [weak appState] itemID, origin in
                guard let appState else { return }
                let existing = StickerDirectOverlayController.shared.stickers.first(where: { $0.id == itemID })
                if let existing {
                    appState.overlay.screenLayer.putItem([
                        "id": existing.id,
                        "kind": "sticker",
                        "title": existing.title,
                        "layer_path": existing.layer,
                        "made_by": existing.madeBy,
                        "x": Double(origin.x),
                        "y": Double(origin.y),
                        "width": Double(existing.size.width),
                        "height": Double(existing.size.height),
                        "rotation_deg": existing.rotationDegrees,
                        "data": [
                            "src": existing.src,
                            "title": existing.title,
                            "width": Double(existing.size.width),
                            "height": Double(existing.size.height),
                            "transparent": true,
                        ],
                    ])
                }
            },
            onLocalResize: { [weak appState] itemID, size in
                guard let appState else { return }
                let existing = StickerDirectOverlayController.shared.stickers.first(where: { $0.id == itemID })
                if let existing {
                    appState.overlay.screenLayer.putItem([
                        "id": existing.id,
                        "kind": "sticker",
                        "title": existing.title,
                        "layer_path": existing.layer,
                        "made_by": existing.madeBy,
                        "x": Double(existing.origin.x),
                        "y": Double(existing.origin.y),
                        "width": Double(size.width),
                        "height": Double(size.height),
                        "rotation_deg": existing.rotationDegrees,
                        "data": [
                            "src": existing.src,
                            "title": existing.title,
                            "width": Double(size.width),
                            "height": Double(size.height),
                            "transparent": true,
                        ],
                    ])
                }
            }
        )
        direct.start()
    }

    /// Silences the unwanted default synthetic chirp/pop when clicking a meme or sticker in the Media Picker,
    /// while respecting any custom audio file explicitly chosen by the user for `sticker.placed`.
    func silenceUnexpectedMediaPickerSound() {
        let engine = SoundFeedbackEngine.shared
        let hasCustomFile = !(engine.customEventFiles[SoundCueEventID.stickerPlaced.rawValue]?.isEmpty ?? true)
        if !hasCustomFile {
            engine.setRuleSelection(.explicit(.off), for: .stickerPlaced)
        }
    }

    /// Drops a catalog sticker onto the active layer with ZERO odd synthetic click sound and registers it
    /// immediately in `StickerDirectOverlayController` for direct hover-delete/drag without Draw Mode.
    @discardableResult
    func placeMediaPickerSticker(_ entry: StickerCatalogEntry, at point: CGPoint? = nil) -> StickerPlacement? {
        guard let appState else { return nil }
        silenceUnexpectedMediaPickerSound()
        ensureDirectStickerOverlayActive()

        let layer = appState.activeSpaceLayerID ?? "overlay"
        let actorID = localActorID
        let origin = point ?? CGPoint(x: 220, y: 180)
        let resolvedSrc = entry.resolvedPlacementSrc(daemonOrigin: appState.daemonHTTPOrigin)
        let placement = StickerPlacement(
            title: entry.label,
            src: resolvedSrc,
            layer: layer,
            madeBy: actorID,
            origin: origin,
            size: entry.size,
            stickerID: entry.id,
            mime: entry.mime ?? "image/png"
        )
        appState.overlay.screenLayer.placeSticker(placement.toBridgePayload())
        StickerDirectOverlayController.shared.upsertLocalSticker(placement)
        let socketPayload = placement.toSocketPlacePayload()
        let path = appState.controlSocketPath
        Task { [weak appState] in
            guard let appState else { return }
            _ = try? await appState.controlSocketSend(path, socketPayload, 4.0)
        }
        statusNote = "Dropped \"\(entry.label)\""
        return placement
    }

    /// Drops a live GIF or viral meme onto the active layer with ZERO odd synthetic click sound, preserving
    /// the daemon's canonical `item_id` so direct hover `✕` (`DELETE /api/items/:id`) removes it everywhere.
    func placeMediaPickerRemoteMedia(_ media: StickerSearchResult, at point: CGPoint? = nil) {
        guard let appState else { return }
        silenceUnexpectedMediaPickerSound()
        ensureDirectStickerOverlayActive()

        let layer = appState.activeSpaceLayerID ?? "overlay"
        let actorID = localActorID
        let origin = point ?? CGPoint(x: 240, y: 180)
        let sz = media.fittedSize
        let targetURL = media.url.isEmpty ? media.previewURL : media.url
        let httpOrigin = appState.daemonHTTPOrigin
        statusNote = "Dropped \"\(media.title)\""

        Task { [weak appState] in
            guard let appState else { return }
            var placedSrc = targetURL
            var placedID = "sticker-\(UUID().uuidString.prefix(8).lowercased())"
            if let endpoint = URL(string: "\(httpOrigin)/api/stickers/place-url") {
                var req = URLRequest(url: endpoint, timeoutInterval: 15)
                req.httpMethod = "POST"
                req.setValue("application/json", forHTTPHeaderField: "Content-Type")
                let body: [String: Any] = [
                    "url": targetURL,
                    "title": media.title,
                    "media_kind": media.kind,
                    "animated": media.isAnimated,
                    "layer": layer,
                    "made_by": actorID,
                    "x": Double(origin.x),
                    "y": Double(origin.y),
                    "width": Double(sz.width),
                    "height": Double(sz.height),
                ]
                req.httpBody = try? JSONSerialization.data(withJSONObject: body)
                if let (data, resp) = try? await URLSession.shared.data(for: req),
                   let http = resp as? HTTPURLResponse,
                   (200..<300).contains(http.statusCode),
                   let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                   let placed = json["placed"] as? [String: Any] {
                    if let daemonID = (placed["item_id"] as? String) ?? (placed["id"] as? String), !daemonID.isEmpty {
                        placedID = daemonID
                    }
                    if let payload = placed["payload"] as? [String: Any],
                       let cachedSrc = payload["src"] as? String,
                       !cachedSrc.isEmpty {
                        placedSrc = cachedSrc
                    }
                }
            }
            await MainActor.run { [weak appState] in
                guard let appState else { return }
                let placement = StickerPlacement(
                    id: placedID,
                    title: media.title,
                    src: placedSrc,
                    layer: layer,
                    madeBy: actorID,
                    origin: origin,
                    size: sz,
                    mime: media.isAnimated ? "image/gif" : "image/jpeg"
                )
                appState.overlay.screenLayer.placeSticker(placement.toBridgePayload())
                StickerDirectOverlayController.shared.upsertLocalSticker(placement)
            }
        }
    }

    var localActorID: String {
        let name = appState?.activeProfileName.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let slug = name
            .lowercased()
            .replacingOccurrences(of: "[^a-z0-9]+", with: "-", options: .regularExpression)
            .trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        return slug.isEmpty ? "actor:me" : "actor:\(slug)"
    }

    var localDisplayName: String {
        let name = appState?.activeProfileName.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return name.isEmpty ? "You" : name
    }

    private func send(_ payload: [String: Any]) async throws -> [String: Any] {
        if let customTransport {
            return try await customTransport(payload)
        }
        guard let appState else {
            throw NSError(domain: "xdive.layers", code: 1, userInfo: [NSLocalizedDescriptionKey: "Not connected"])
        }
        return try await appState.controlSocketSend(appState.controlSocketPath, payload, 4.0)
    }

    private func ensureGrantIfNeeded() async throws {
        guard !grantEnsured else { return }
        _ = try await send([
            "op": "space_layer_grant",
            "space_id": spaceID,
            "actor_id": localActorID,
            "role": "owner",
            "actor_kind": "actor",
            "space_owner": localActorID,
            "title": "Workspace",
        ])
        grantEnsured = true
    }

    func refresh() async {
        isLoading = true
        defer { isLoading = false }
        do {
            try await ensureGrantIfNeeded()
            let filterReply = try await send([
                "op": "space_layer_filter",
                "space_id": spaceID,
                "requester_actor_id": localActorID,
                "include_hidden": true,
            ])
            let items = filterReply["items"] as? [[String: Any]] ?? []
            var built = Self.buildLayers(
                from: items,
                localActorID: localActorID,
                localDisplayName: localDisplayName,
                liveActors: appState?.actors ?? []
            )
            if built.isEmpty, appState?.status == .connected {
                built = Self.seedFromConnectedActors(
                    localActorID: localActorID,
                    localDisplayName: localDisplayName,
                    liveActors: appState?.actors ?? []
                )
            }
            layers = built
            isOffline = false
            statusNote = nil
            if !built.contains(where: { $0.id == soloLayerID }) { soloLayerID = nil }
            try await showOnScreen()
            if activeLayerID == nil || !built.contains(where: { $0.id == activeLayerID }) {
                activeLayerID = built.first?.id
                appState?.activeSpaceLayerID = activeLayerID
            }
        } catch {
            grantEnsured = false
            isOffline = true
            statusNote = nil
            if layers.isEmpty {
                layers = []
            }
        }
    }

    @discardableResult
    func createLayer(title rawTitle: String, parentLayerID: String? = nil) async -> Bool {
        let title = rawTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty else { return false }
        let slug = title
            .lowercased()
            .replacingOccurrences(of: "[^a-z0-9]+", with: "-", options: .regularExpression)
            .trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        let suffix = String(UUID().uuidString.prefix(6)).lowercased()
        let layerID = "layer:\(slug.isEmpty ? "layer" : slug)-\(suffix)"
        let nextOrder = (layers.map(\.order).max() ?? -1) + 1

        var metaPayload: [String: Any] = [
            "title": title,
            "order": nextOrder,
        ]
        if let parentLayerID, !parentLayerID.isEmpty {
            metaPayload["parent_layer_id"] = parentLayerID
        }

        let item: [String: Any] = [
            "item_id": "layer-meta:\(layerID)",
            "space_id": spaceID,
            "layer_id": layerID,
            "actor_id": localActorID,
            "actor_kind": "actor",
            "made_by": localActorID,
            "kind": "layer_meta",
            "hidden": false,
            "deleted": false,
            "payload": metaPayload,
        ]

        do {
            try await ensureGrantIfNeeded()
            _ = try await send([
                "op": "space_layer_publish",
                "requester_actor_id": localActorID,
                "item": item,
            ])
            let parentDepth = parentLayerID.flatMap { pid in layers.first(where: { $0.id == pid })?.depth }
            let row = SpaceLayerRow(
                id: layerID,
                title: title,
                actorID: localActorID,
                actorName: localDisplayName,
                actorKind: "actor",
                provider: nil,
                parentLayerID: parentLayerID,
                depth: parentDepth.map { $0 + 1 } ?? 0,
                visible: true,
                itemCount: 0,
                order: nextOrder
            )
            layers = Self.orderHierarchically(layers + [row])
            activeLayerID = layerID
            appState?.activeSpaceLayerID = layerID
            isOffline = false
            draftTitle = ""
            draftParentID = nil
            isAddingLayer = false
            statusNote = "Created \"\(title)\""
            return true
        } catch {
            statusNote = "Could not create layer while xdive is offline."
            return false
        }
    }

    func toggleVisibility(for layerID: String) async {
        guard let idx = layers.firstIndex(where: { $0.id == layerID }) else { return }
        let layer = layers[idx]
        let nextVisible = !layer.visible
        layers[idx].visible = nextVisible
        if !nextVisible && soloLayerID == layerID {
            soloLayerID = nil
        }

        var metaPayload: [String: Any] = [
            "title": layer.title,
            "order": layer.order,
        ]
        if let parent = layer.parentLayerID {
            metaPayload["parent_layer_id"] = parent
        }
        let item: [String: Any] = [
            "item_id": "layer-meta:\(layer.id)",
            "space_id": spaceID,
            "layer_id": layer.id,
            "actor_id": layer.actorID,
            "actor_kind": layer.actorKind,
            "made_by": localActorID,
            "kind": "layer_meta",
            "hidden": !nextVisible,
            "deleted": false,
            "payload": metaPayload,
        ]

        do {
            try await ensureGrantIfNeeded()
            _ = try await send([
                "op": "space_layer_publish",
                "requester_actor_id": localActorID,
                "item": item,
            ])
            try await showOnScreen()
        } catch {
            layers[idx].visible = layer.visible
            statusNote = "Could not update layer visibility."
        }
    }

    func toggleSolo(for layerID: String) async {
        guard layers.contains(where: { $0.id == layerID }) else { return }
        let previousSolo = soloLayerID
        let nextSolo: String? = (soloLayerID == layerID) ? nil : layerID
        soloLayerID = nextSolo
        if nextSolo != nil, let idx = layers.firstIndex(where: { $0.id == layerID }) {
            layers[idx].visible = true
        }
        do {
            try await showOnScreen()
            let only = layers.first(where: { $0.id == nextSolo })
            statusNote = only.map { "Showing only \($0.title)" } ?? "Showing all visible layers"
        } catch {
            soloLayerID = previousSolo
            statusNote = "Could not change solo layer."
        }
    }

    func selectActiveLayer(_ layerID: String) {
        activeLayerID = layerID
        appState?.activeSpaceLayerID = layerID
    }

    func removeLayer(_ layerID: String) async {
        guard let idx = layers.firstIndex(where: { $0.id == layerID }) else { return }
        let layer = layers[idx]
        let item: [String: Any] = [
            "item_id": "layer-meta:\(layer.id)",
            "space_id": spaceID,
            "layer_id": layer.id,
            "actor_id": layer.actorID,
            "actor_kind": layer.actorKind,
            "made_by": localActorID,
            "kind": "layer_meta",
            "hidden": true,
            "deleted": true,
            "payload": ["title": layer.title],
        ]
        do {
            try await ensureGrantIfNeeded()
            _ = try await send([
                "op": "space_layer_publish",
                "requester_actor_id": localActorID,
                "item": item,
            ])
            layers.remove(at: idx)
            if activeLayerID == layerID {
                activeLayerID = layers.first?.id
                appState?.activeSpaceLayerID = activeLayerID
            }
            if soloLayerID == layerID {
                soloLayerID = nil
                try await showOnScreen()
            }
        } catch {
            statusNote = "Could not remove layer."
        }
    }

    func openDrawingToolbar() {
        if let appState {
            appState.openDrawingAndLayersToolbar()
        } else {
            NotificationCenter.default.post(name: ScreenLayerHostController.toggleDrawingToolsNotification, object: nil)
        }
    }

    /// Whether each layer shows: a hidden layer hides the layers inside it, and "only this one" hides the rest.
    static func shown(_ layers: [SpaceLayerRow], only solo: String?) -> [String: Bool] {
        let byID = Dictionary(layers.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return byID.mapValues { layer in
            if let solo { return layer.id == solo }
            var seen: Set<String> = []
            var next: SpaceLayerRow? = layer
            while let at = next, seen.insert(at.id).inserted {
                if !at.visible { return false }
                next = at.parentLayerID.flatMap { byID[$0] }
            }
            return true
        }
    }

    /// The drawing layer on every screen follows the service's layer list, so that is where a layer is hidden.
    private func showOnScreen() async throws {
        var want = Self.shown(layers, only: soloLayerID)
        for path in hiddenForSolo { want[path] = true }
        hiddenForSolo = []
        let listed = try await send(["op": "layers"])["layers"] as? [[String: Any]] ?? []
        var shownNow: [String: Bool] = [:]
        for row in listed {
            guard let path = row["path"] as? String else { continue }
            shownNow[path] = (row["visible"] as? Bool) ?? true
            // Layers this pane doesn't list, such as the one things land on when no layer is picked.
            if soloLayerID != nil, !layers.contains(where: { $0.id == path }), shownNow[path] == true {
                want[path] = false
                hiddenForSolo.insert(path)
            }
        }
        for (path, visible) in want where (shownNow[path] ?? true) != visible {
            _ = try await send([
                "op": "layers", "action": "update", "path": path, "visible": visible,
                "name": layers.first(where: { $0.id == path })?.title ?? path,
            ])
        }
        StickerDirectOverlayController.shared.hiddenLayers = Set(want.filter { !$0.value }.keys)
    }

    // MARK: - Pure Hierarchy & Item Grouping

    static func buildLayers(
        from items: [[String: Any]],
        localActorID: String,
        localDisplayName: String,
        liveActors: [ActorSeen]
    ) -> [SpaceLayerRow] {
        struct Bucket {
            var title: String?
            var actorID: String
            var actorKind: String
            var parentLayerID: String?
            var hidden: Bool = false
            var itemCount: Int = 0
            var order: Int = 0
        }

        let liveByID = Dictionary(uniqueKeysWithValues: liveActors.map { ($0.id, $0) })
        var buckets: [String: Bucket] = [:]

        for item in items {
            if (item["deleted"] as? Bool) == true { continue }
            guard let layerID = item["layer_id"] as? String, !layerID.isEmpty else { continue }
            let actorID = (item["actor_id"] as? String) ?? localActorID
            let actorKind = (item["actor_kind"] as? String) ?? "actor"
            let kind = (item["kind"] as? String) ?? ""
            let hidden = (item["hidden"] as? Bool) ?? false
            let payload = item["payload"] as? [String: Any] ?? [:]

            var bucket = buckets[layerID] ?? Bucket(actorID: actorID, actorKind: actorKind, order: buckets.count)
            if kind == "layer_meta" {
                if let t = payload["title"] as? String, !t.isEmpty { bucket.title = t }
                if let p = payload["parent_layer_id"] as? String, !p.isEmpty { bucket.parentLayerID = p }
                if let ord = payload["order"] as? Int { bucket.order = ord }
                bucket.hidden = hidden
            } else {
                bucket.itemCount += 1
                if bucket.title == nil, let t = payload["title"] as? String, !t.isEmpty {
                    bucket.title = t
                }
                if bucket.parentLayerID == nil, let p = payload["parent_layer_id"] as? String, !p.isEmpty {
                    bucket.parentLayerID = p
                }
            }
            buckets[layerID] = bucket
        }

        var rows: [SpaceLayerRow] = buckets.compactMap { layerID, b in
            let liveActor = liveByID[b.actorID]
            let isRawTransportBucket = ActiveActors.isInternalTransportID(b.actorID)
                && (liveActor == nil || ActiveActors.isInternalTransportID(liveActor?.name ?? ""))
            // Hide empty persisted/auto-created layers owned solely by an unnamed internal transport socket.
            if isRawTransportBucket && b.itemCount == 0 && (liveActor?.speaking != true) {
                return nil
            }
            let actorName: String = {
                if b.actorID == localActorID { return localDisplayName }
                if let liveActor {
                    let clean = ActiveActors.shortName(for: liveActor.name)
                    return clean.isEmpty ? "Agent" : clean
                }
                if ActiveActors.isInternalTransportID(b.actorID) {
                    return "Agent"
                }
                let parts = b.actorID.split(separator: ":")
                let tail = parts.last.map(String.init) ?? b.actorID
                if ActiveActors.isInternalTransportID(tail) {
                    return "Agent"
                }
                return tail.isEmpty ? "Actor" : tail.capitalized
            }()
            let fallbackTitle = b.actorID == localActorID ? "My canvas" : "\(actorName)'s layer"
            let resolvedTitle: String = {
                guard let raw = b.title, !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    return fallbackTitle
                }
                return ActiveActors.sanitizeLayerTitle(raw, fallbackActorName: actorName)
            }()
            return SpaceLayerRow(
                id: layerID,
                title: resolvedTitle,
                actorID: b.actorID,
                actorName: actorName,
                actorKind: b.actorKind,
                provider: liveActor?.provider,
                parentLayerID: b.parentLayerID,
                depth: 0,
                visible: !b.hidden,
                itemCount: b.itemCount,
                order: b.order
            )
        }

        let existingActors = Set(rows.map(\.actorID))
        for actor in liveActors where !existingActors.contains(actor.id) {
            if ActiveActors.isUnnamedInternalTransportActor(actor) { continue }
            let short = ActiveActors.shortName(for: actor.name)
            rows.append(SpaceLayerRow(
                id: "layer:\(actor.id)",
                title: "\(short)'s layer",
                actorID: actor.id,
                actorName: short,
                actorKind: "actor",
                provider: actor.provider,
                parentLayerID: nil,
                depth: 0,
                visible: true,
                itemCount: 0,
                order: rows.count
            ))
        }

        return orderHierarchically(rows)
    }

    static func seedFromConnectedActors(
        localActorID: String,
        localDisplayName: String,
        liveActors: [ActorSeen]
    ) -> [SpaceLayerRow] {
        var rows: [SpaceLayerRow] = [
            SpaceLayerRow(
                id: "layer:\(localActorID)",
                title: "My canvas",
                actorID: localActorID,
                actorName: localDisplayName,
                actorKind: "actor",
                provider: nil,
                parentLayerID: nil,
                depth: 0,
                visible: true,
                itemCount: 0,
                order: 0
            ),
        ]
        for actor in liveActors {
            if ActiveActors.isUnnamedInternalTransportActor(actor) { continue }
            let short = ActiveActors.shortName(for: actor.name)
            rows.append(SpaceLayerRow(
                id: "layer:\(actor.id)",
                title: "\(short)'s layer",
                actorID: actor.id,
                actorName: short,
                actorKind: "actor",
                provider: actor.provider,
                parentLayerID: nil,
                depth: 0,
                visible: true,
                itemCount: 0,
                order: rows.count
            ))
        }
        return rows
    }

    /// Computes cycle-safe nesting depth and flattens parent → children cleanly.
    static func orderHierarchically(_ rows: [SpaceLayerRow]) -> [SpaceLayerRow] {
        let byID = Dictionary(uniqueKeysWithValues: rows.map { ($0.id, $0) })
        let sorted = rows.sorted { lhs, rhs in
            if lhs.order != rhs.order { return lhs.order < rhs.order }
            return lhs.title.localizedCaseInsensitiveCompare(rhs.title) == .orderedAscending
        }

        var childrenByParent: [String: [SpaceLayerRow]] = [:]
        var roots: [SpaceLayerRow] = []
        for row in sorted {
            if let pid = row.parentLayerID, pid != row.id, byID[pid] != nil {
                childrenByParent[pid, default: []].append(row)
            } else {
                roots.append(row)
            }
        }

        var result: [SpaceLayerRow] = []
        var visited = Set<String>()

        func walk(_ node: SpaceLayerRow, depth: Int) {
            guard visited.insert(node.id).inserted else { return }
            var copy = node
            copy.depth = min(depth, 4)
            result.append(copy)
            for child in childrenByParent[node.id] ?? [] {
                walk(child, depth: depth + 1)
            }
        }

        for root in roots {
            walk(root, depth: 0)
        }
        for remaining in sorted where !visited.contains(remaining.id) {
            walk(remaining, depth: 0)
        }
        return result
    }

    static func previewSample(offline: Bool = false) -> SpaceLayersController {
        let ctrl = SpaceLayersController()
        ctrl.isOffline = offline
        if offline {
            ctrl.layers = []
            return ctrl
        }
        ctrl.layers = orderHierarchically([
            SpaceLayerRow(
                id: "layer:me",
                title: "My canvas",
                actorID: "actor:alex",
                actorName: "Alex",
                actorKind: "actor",
                provider: nil,
                parentLayerID: nil,
                depth: 0,
                visible: true,
                itemCount: 4,
                order: 0
            ),
            SpaceLayerRow(
                id: "layer:review-callouts",
                title: "Design review notes",
                actorID: "actor:alex",
                actorName: "Alex",
                actorKind: "actor",
                provider: nil,
                parentLayerID: "layer:me",
                depth: 1,
                visible: true,
                itemCount: 2,
                order: 1
            ),
            SpaceLayerRow(
                id: "layer:ada",
                title: "Ada · Research",
                actorID: "actor:ada",
                actorName: "Ada",
                actorKind: "actor",
                provider: "anthropic",
                parentLayerID: nil,
                depth: 0,
                visible: true,
                itemCount: 5,
                order: 2
            ),
            SpaceLayerRow(
                id: "layer:theo",
                title: "Theo · Layout check",
                actorID: "actor:theo",
                actorName: "Theo",
                actorKind: "actor",
                provider: "openai",
                parentLayerID: "layer:ada",
                depth: 1,
                visible: false,
                itemCount: 1,
                order: 3
            ),
        ])
        ctrl.activeLayerID = "layer:me"
        ctrl.soloLayerID = nil
        return ctrl
    }
}

// MARK: - Settings Pane View (Settings > Layers)

struct SpaceLayersView: View {
    @ObservedObject var state: AppState
    @ObservedObject var controller: SpaceLayersController
    var onCompactTitleChange: ((Bool) -> Void)? = nil
    var staticSnapshot: Bool = false
    @Environment(\.colorScheme) private var colorScheme

    init(
        state: AppState,
        controller: SpaceLayersController? = nil,
        onCompactTitleChange: ((Bool) -> Void)? = nil,
        staticSnapshot: Bool = false
    ) {
        self.state = state
        self.controller = controller ?? state.spaceLayers
        self.onCompactTitleChange = onCompactTitleChange
        self.staticSnapshot = staticSnapshot
    }

    @ViewBuilder
    private var sectionsContent: some View {
        LayersStackMiniPreview(
            layers: controller.layers,
            activeLayerID: controller.activeLayerID,
            soloLayerID: controller.soloLayerID,
            onSelectLayer: { controller.selectActiveLayer($0) }
        )

        if controller.isOffline && controller.layers.isEmpty {
            offlineEmptyCard
        } else {
            workspaceControlsSection
            stickersAndPointerSection
            stackedLayersSection
        }
    }

    var body: some View {
        Group {
            if staticSnapshot {
                VStack(alignment: .leading, spacing: SettingsMetrics.sectionSpacing) {
                    SettingsPaneHeroHeader(pane: .layers)
                    sectionsContent
                }
                .padding(.horizontal, SettingsMetrics.contentHorizontalPadding)
                .padding(.top, 8)
                .padding(.bottom, 24)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            } else {
                SettingsPaneScroll(pane: .layers, onCompactTitleChange: onCompactTitleChange) {
                    sectionsContent
                }
            }
        }
        .task {
            if !staticSnapshot && controller.layers.isEmpty && !controller.isOffline {
                await controller.refresh()
            }
        }
    }

    private static let layersHelp = SettingHelpContent(
        id: "settings.space-layers",
        title: "Layers",
        summary: "Organize marks, notes, and placed items into stacked layers. Solo a layer to focus on it, or toggle Drawing tools (⌘⇧D) to draw and edit live on screen."
    )

    private var workspaceControlsSection: some View {
        let visibleCount = controller.layers.filter(\.visible).count
        let totalCount = controller.layers.count
        let subtitle: String? = {
            if let note = controller.statusNote, !note.isEmpty { return note }
            if let soloID = controller.soloLayerID, let solo = controller.layers.first(where: { $0.id == soloID }) {
                return "Soloing \(solo.title)"
            }
            if totalCount == 0 { return nil }
            return "\(visibleCount) of \(totalCount) visible"
        }()

        return SettingsSection(title: "Workspace") {
            ScreenLookSettingsRow(
                title: "Layers",
                subtitle: subtitle,
                help: Self.layersHelp,
                preventTitleTruncation: true
            ) {
                HStack(spacing: ScreenLookControlMetrics.gap) {
                    ScreenLookTactileButton(
                        title: "New layer",
                        symbol: "plus",
                        variant: .secondary,
                        accessibilityLabelText: "New layer"
                    ) {
                        withAnimation(Theme.Motion.snappy) {
                            controller.isAddingLayer.toggle()
                        }
                    }

                    ScreenLookTactileButton(
                        title: "GIFs & Stickers",
                        symbol: "face.smiling",
                        variant: .secondary,
                        tooltip: "Open live overlay toolbar to drop GIFs, memes & stickers",
                        accessibilityLabelText: "Open GIFs and Stickers toolbar"
                    ) {
                        controller.openDrawingToolbar()
                    }

                    ScreenLookTactileButton(
                        title: "Drawing tools",
                        symbol: "pencil.and.outline",
                        shortcut: "⌘⇧D",
                        variant: .secondary,
                        tooltip: "Open the Drawing and Layers toolbar (⌘⇧D)",
                        accessibilityLabelText: "Open Drawing and Layers toolbar"
                    ) {
                        controller.openDrawingToolbar()
                    }
                }
            }

            if controller.isAddingLayer {
                newLayerFormRow
            }
        }
    }

    private static let stickersHelp = SettingHelpContent(
        id: "settings.space-stickers",
        title: "GIFs, Memes & Stickers",
        summary: "Search live animated GIFs and viral memes, or drop 48 crisp Y2K 3D & Unhinged die-cut stickers in 1 click. You can also drag any .gif, .png, or .webp onto the active layer, or press ⌘V to paste."
    )

    private var stickersAndPointerSection: some View {
        SettingsSection(title: "GIFs, Memes & Stickers") {
            ScreenLookSettingsRow(
                title: "Media picker",
                subtitle: "Live GIFs & memes · 48 transparent stickers · ⌘V paste",
                help: Self.stickersHelp,
                preventTitleTruncation: true
            ) {
                HStack(spacing: ScreenLookMetrics.actionClusterSpacing) {
                    ScreenLookTactileButton(
                        title: "Paste image",
                        symbol: "doc.on.clipboard",
                        shortcut: "⌘V",
                        variant: .secondary,
                        tooltip: "Paste clipboard image or GIF as a transparent sticker",
                        accessibilityLabelText: "Paste clipboard image as sticker"
                    ) {
                        controller.silenceUnexpectedMediaPickerSound()
                        controller.ensureDirectStickerOverlayActive()
                        if let pasted = state.pasteStickerFromClipboard() {
                            StickerDirectOverlayController.shared.upsertLocalSticker(pasted)
                            controller.statusNote = "Pasted transparent sticker"
                        } else {
                            controller.statusNote = "Copy an image or GIF first to paste"
                        }
                    }
                }
            }

            ScreenOpener.open("screen:xdive/gifs-and-stickers") { StickerGifMemePickerView(
                daemonBaseURL: state.daemonHTTPOrigin,
                onSelectSticker: { entry in
                    _ = controller.placeMediaPickerSticker(entry)
                },
                onSelectRemoteMedia: { media in
                    controller.placeMediaPickerRemoteMedia(media)
                }
            ) }
            .onAppear {
                controller.silenceUnexpectedMediaPickerSound()
                controller.ensureDirectStickerOverlayActive()
            }
            .padding(.horizontal, ScreenLookMetrics.rowHorizontalPadding)
            .padding(.bottom, ScreenLookMetrics.rowVerticalPadding)
        }
    }

    private var newLayerFormRow: some View {
        let parentOptions: [ScreenLookDropdownOption<String>] = [
            ScreenLookDropdownOption(value: "", label: "Top level", symbol: "square.3.layers.3d")
        ] + controller.layers.map { layer in
            ScreenLookDropdownOption(value: layer.id, label: layer.title, symbol: "arrow.turn.down.right")
        }

        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                ScreenLookTextField(
                    placeholder: "Layer name (for example: Review notes)",
                    text: $controller.draftTitle
                ) {
                    Task { await controller.createLayer(title: controller.draftTitle, parentLayerID: controller.draftParentID) }
                }

                if !controller.layers.isEmpty {
                    ScreenLookDropdown(
                        selection: Binding(
                            get: { controller.draftParentID ?? "" },
                            set: { controller.draftParentID = $0.isEmpty ? nil : $0 }
                        ),
                        options: parentOptions,
                        placeholder: "Top level",
                        minWidth: 132,
                        maxWidth: 164,
                        accessibilityLabel: "Nest under layer"
                    )
                }

                ScreenLookTactileButton(title: "Add", variant: .primary) {
                    Task { await controller.createLayer(title: controller.draftTitle, parentLayerID: controller.draftParentID) }
                }
                .disabled(controller.draftTitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

                ScreenLookTactileButton(title: "Cancel", variant: .secondary) {
                    withAnimation(Theme.Motion.snappy) {
                        controller.draftTitle = ""
                        controller.draftParentID = nil
                        controller.isAddingLayer = false
                    }
                }
            }
        }
        .padding(.horizontal, ScreenLookMetrics.rowHorizontalPadding)
        .padding(.vertical, ScreenLookMetrics.rowVerticalPadding)
    }

    private var stackedLayersSection: some View {
        SettingsSection(title: "Stacked layers") {
            if controller.layers.isEmpty {
                VStack(spacing: 10) {
                    SettingsSidebarIconTile(symbol: "square.3.layers.3d", selected: false, size: 36)
                    Text("No layers yet")
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundStyle(P.ink)
                }
                .frame(maxWidth: .infinity)
                .padding(.horizontal, SettingsMetrics.rowHorizontalPadding)
                .padding(.vertical, 24)
            } else {
                ForEach(controller.layers) { layer in
                    SpaceLayerItemRow(
                        layer: layer,
                        isActive: controller.activeLayerID == layer.id,
                        isSolo: controller.soloLayerID == layer.id,
                        isDimmedByOtherSolo: controller.soloLayerID != nil && controller.soloLayerID != layer.id,
                        onSelect: { controller.selectActiveLayer(layer.id) },
                        onToggleVisibility: { Task { await controller.toggleVisibility(for: layer.id) } },
                        onToggleSolo: { Task { await controller.toggleSolo(for: layer.id) } }
                    )
                }
            }
        }
    }

    private var offlineEmptyCard: some View {
        SettingsGroupCard {
            VStack(spacing: 12) {
                SettingsSidebarIconTile(symbol: "square.3.layers.3d", selected: false, size: 36)
                VStack(spacing: 4) {
                    Text("Layers are paused while offline")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(P.ink)
                }
                HStack(spacing: ScreenLookControlMetrics.gap) {
                    ScreenLookTactileButton(title: "Try again", variant: .secondary) {
                        Task { await controller.refresh() }
                    }

                    ScreenLookTactileButton(title: "Drawing tools (⌘⇧D)", variant: .secondary) {
                        controller.openDrawingToolbar()
                    }
                }
                .padding(.top, 2)
            }
            .frame(maxWidth: .infinity)
            .padding(.horizontal, SettingsMetrics.rowHorizontalPadding)
            .padding(.vertical, 34)
        }
    }
}

/// Single clean stacked layer row with depth indentation, active badge, solo toggle, and visibility eye.
struct SpaceLayerItemRow: View {
    let layer: SpaceLayerRow
    let isActive: Bool
    let isSolo: Bool
    let isDimmedByOtherSolo: Bool
    let onSelect: () -> Void
    let onToggleVisibility: () -> Void
    let onToggleSolo: () -> Void

    @Environment(\.colorScheme) private var colorScheme

    private var subtitleText: String {
        let items = layer.itemCount == 1 ? "1 item" : "\(layer.itemCount) items"
        if isSolo { return "\(layer.actorName) · Solo · \(items)" }
        if !layer.visible { return "\(layer.actorName) · Hidden" }
        return "\(layer.actorName) · \(items)"
    }

    var body: some View {
        let isDark = colorScheme == .dark
        let indent = CGFloat(layer.depth) * 18

        HStack(spacing: 10) {
            if layer.depth > 0 {
                Image(systemName: "arrow.turn.down.right")
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(P.ink3)
                    .padding(.leading, max(0, indent - 12))
                    .accessibilityHidden(true)
            }

            Button(action: onSelect) {
                HStack(spacing: 10) {
                    if let provider = layer.provider {
                        ActorIdentityStack(
                            actorId: layer.actorName,
                            size: 26,
                            status: .idle,
                            speechLevel: 0,
                            provider: provider
                        )
                    } else {
                        SettingsSidebarIconTile(
                            symbol: "square.3.layers.3d",
                            selected: isActive,
                            size: 26
                        )
                    }

                    VStack(alignment: .leading, spacing: 1.5) {
                        HStack(spacing: 6) {
                            Text(layer.title)
                                .font(.system(size: 13, weight: isActive ? .semibold : .medium))
                                .foregroundStyle(layer.visible && !isDimmedByOtherSolo ? P.ink : P.ink3)
                                .lineLimit(1)
                            if isActive {
                                Text("Active")
                                    .font(.system(size: 10, weight: .semibold))
                                    .foregroundStyle(P.ink2)
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 1.5)
                                    .background(
                                        RoundedRectangle(cornerRadius: Theme.Radius.chip, style: .continuous)
                                            .fill(isDark ? Color.white.opacity(0.10) : Color.black.opacity(0.06))
                                    )
                            }
                        }
                        Text(subtitleText)
                            .font(T.caption)
                            .foregroundStyle(P.ink3)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 4)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Select layer \(layer.title)")
            .accessibilityAddTraits(isActive ? .isSelected : [])

            HStack(spacing: ScreenLookControlMetrics.gap) {
                ScreenLookTactileButton(
                    title: "Solo",
                    variant: isSolo ? .secondary : .subtle,
                    isActive: isSolo,
                    tooltip: isSolo ? "Show all layers" : "Show only this layer",
                    accessibilityLabelText: isSolo ? "Un-solo \(layer.title)" : "Solo \(layer.title)",
                    action: onToggleSolo
                )

                ScreenLookTactileButton(
                    symbol: layer.visible ? "eye" : "eye.slash",
                    variant: .subtle,
                    isActive: !layer.visible,
                    tooltip: layer.visible ? "Hide layer" : "Show layer",
                    accessibilityLabelText: layer.visible ? "Hide \(layer.title)" : "Show \(layer.title)",
                    action: onToggleVisibility
                )
            }
        }
        .padding(.horizontal, ScreenLookMetrics.rowHorizontalPadding)
        .padding(.vertical, ScreenLookMetrics.rowVerticalPadding)
        .frame(minHeight: ScreenLookMetrics.rowMinHeight)
        .opacity(isDimmedByOtherSolo ? 0.55 : 1.0)
    }
}

// MARK: - Interactive Minimalist Layers Visual Explainer (`LayersStackMiniPreview`)

/// Crisp 3-second interactive visual explainer at the top of Settings > Layers demonstrating
/// stacked transparent actor layers floating above the desktop. Clicking a plane selects it;
/// soloing or hiding layers below reflects live in the stack.
struct LayersStackMiniPreview: View {
    let layers: [SpaceLayerRow]
    let activeLayerID: String?
    let soloLayerID: String?
    let onSelectLayer: (String) -> Void

    @ViewState private var hoveredID: String? = nil
    @Environment(\.colorScheme) private var colorScheme

    private struct PreviewPlane: Identifiable {
        let id: String
        let title: String
        let actorLabel: String
        let accent: Color
        let symbol: String
        let visible: Bool
        let isReal: Bool
    }

    private var planes: [PreviewPlane] {
        let accents: [Color] = [P.sky, P.canopy, P.landed, P.hold]
        let symbols = ["pencil.tip", "sparkles", "hand.point.up.left", "note.text"]
        if layers.isEmpty {
            return [
                PreviewPlane(id: "demo-base", title: "Your canvas", actorLabel: "You", accent: P.sky, symbol: "pencil.tip", visible: true, isReal: false),
                PreviewPlane(id: "demo-agent", title: "AI callouts", actorLabel: "Agent", accent: P.canopy, symbol: "sparkles", visible: true, isReal: false),
                PreviewPlane(id: "demo-notes", title: "Review pins", actorLabel: "Teammate", accent: P.landed, symbol: "mappin", visible: true, isReal: false),
            ]
        }
        return Array(layers.prefix(4).enumerated()).map { idx, row in
            PreviewPlane(
                id: row.id,
                title: row.title,
                actorLabel: row.actorName,
                accent: accents[idx % accents.count],
                symbol: symbols[idx % symbols.count],
                visible: row.visible,
                isReal: true
            )
        }
    }

    var body: some View {
        let isDark = colorScheme == .dark
        let items = planes

        SettingsGroupCard {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 14) {
                    ZStack(alignment: .center) {
                        // Subtle base desktop sheet
                        RoundedRectangle(cornerRadius: ScreenLookMetrics.cornerRadius, style: .continuous)
                            .fill(isDark ? Color.white.opacity(0.03) : Color.black.opacity(0.025))
                            .overlay(
                                RoundedRectangle(cornerRadius: ScreenLookMetrics.cornerRadius, style: .continuous)
                                    .strokeBorder(P.hairline, style: StrokeStyle(lineWidth: 0.75, dash: [3, 3]))
                            )
                            .frame(width: 196, height: 64)
                            .offset(x: -10, y: 18)

                        ForEach(Array(items.enumerated()), id: \.element.id) { index, plane in
                            let isSolo = soloLayerID == plane.id
                            let isActive = activeLayerID == plane.id || (!plane.isReal && index == 1)
                            let dimmedBySolo = soloLayerID != nil && !isSolo
                            let effectiveOpacity: Double = !plane.visible ? 0.22 : (dimmedBySolo ? 0.30 : 1.0)
                            let isHovered = hoveredID == plane.id
                            let xShift = CGFloat(index) * 14 - CGFloat(items.count - 1) * 7
                            let yShift = CGFloat(items.count - 1 - index) * 12 - 14 + (isSolo || isHovered ? -4 : 0)

                            Button {
                                if plane.isReal {
                                    onSelectLayer(plane.id)
                                }
                            } label: {
                                HStack(spacing: 6) {
                                    Image(systemName: plane.symbol)
                                        .font(.system(size: 10, weight: .semibold))
                                        .foregroundStyle(plane.accent)
                                        .frame(width: 18, height: 18)
                                        .background(
                                            RoundedRectangle(cornerRadius: 5, style: .continuous)
                                                .fill(plane.accent.opacity(isDark ? 0.20 : 0.14))
                                        )
                                    VStack(alignment: .leading, spacing: 1) {
                                        Text(plane.title)
                                            .font(.system(size: 10.5, weight: .semibold))
                                            .foregroundStyle(P.ink)
                                            .lineLimit(1)
                                        Text(plane.actorLabel)
                                            .font(.system(size: 9))
                                            .foregroundStyle(P.ink3)
                                            .lineLimit(1)
                                    }
                                    Spacer(minLength: 4)
                                    if isSolo {
                                        Text("Solo")
                                            .font(.system(size: 8.5, weight: .bold))
                                            .foregroundStyle(P.canopy)
                                            .padding(.horizontal, 5)
                                            .padding(.vertical, 1.5)
                                            .background(Capsule().fill(P.canopySoft))
                                    }
                                }
                                .padding(.horizontal, 9)
                                .padding(.vertical, 6)
                                .frame(width: 176, height: 34)
                                .background(
                                    RoundedRectangle(cornerRadius: ScreenLookMetrics.cornerRadius, style: .continuous)
                                        .fill(isDark ? Color(.sRGB, red: 0.16, green: 0.17, blue: 0.19, opacity: 0.92) : Color.white.opacity(0.95))
                                        .shadow(color: Color.black.opacity(isDark ? 0.30 : 0.08), radius: 5, y: 2)
                                )
                                .overlay(
                                    RoundedRectangle(cornerRadius: ScreenLookMetrics.cornerRadius, style: .continuous)
                                        .strokeBorder(
                                            isSolo ? P.canopy : (isActive ? plane.accent.opacity(0.65) : P.glassBorder),
                                            lineWidth: (isSolo || isActive) ? 1.1 : 0.65
                                        )
                                )
                            }
                            .buttonStyle(.plain)
                            .opacity(effectiveOpacity)
                            .offset(x: xShift, y: yShift)
                            .onHover { over in
                                hoveredID = over ? plane.id : (hoveredID == plane.id ? nil : hoveredID)
                            }
                            .accessibilityLabel("Preview layer \(plane.title)")
                        }
                    }
                    .frame(width: 230, height: 96)
                    .animation(Theme.Motion.snappy, value: activeLayerID)
                    .animation(Theme.Motion.snappy, value: soloLayerID)

                    VStack(alignment: .leading, spacing: 5) {
                        Text("Stacked actor layers")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(P.ink)
                        Text("Every person and AI draws on their own transparent sheet above your apps. Hide a noisy layer or solo one to focus.")
                            .font(T.caption)
                            .foregroundStyle(P.ink2)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .padding(.horizontal, ScreenLookMetrics.rowHorizontalPadding)
            .padding(.vertical, 12)
        }
    }
}
