import AppKit
import CoreGraphics
import Foundation
import XdiveCore

// MARK: - Open JSON Spatial Chrome Contract (`SurfacePlacement`)

/// Open JSON placement state for the tear-off / dockable `PopoverPanel`.
/// Uses open string `anchor` values (`"menu_bar"` | `"floating"`, zero closed enums)
/// and display-relative normalized `(x, y)` coordinates so unplugging an external
/// display always clamps safely back onto the visible primary screen.
struct SurfacePlacement: Codable, Equatable, Sendable {
    static let anchorMenuBar = "menu_bar"
    static let anchorFloating = "floating"
    static let primaryDisplayID = "primary"

    var anchor: String
    var x: Double
    var y: Double
    var display_id: String

    var isFloating: Bool {
        anchor.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == Self.anchorFloating
    }

    static let dockedDefault = SurfacePlacement(
        anchor: anchorMenuBar,
        x: 0.5,
        y: 0.92,
        display_id: primaryDisplayID
    )

    init(
        anchor: String = SurfacePlacement.anchorMenuBar,
        x: Double = 0.5,
        y: Double = 0.92,
        display_id: String = SurfacePlacement.primaryDisplayID
    ) {
        self.anchor = anchor
        self.x = min(1.0, max(0.0, x))
        self.y = min(1.0, max(0.0, y))
        let trimmed = display_id.trimmingCharacters(in: .whitespacesAndNewlines)
        self.display_id = trimmed.isEmpty ? Self.primaryDisplayID : trimmed
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let rawAnchor = (try? c.decodeIfPresent(String.self, forKey: .anchor)) ?? Self.anchorMenuBar
        let rawX = (try? c.decodeIfPresent(Double.self, forKey: .x)) ?? 0.5
        let rawY = (try? c.decodeIfPresent(Double.self, forKey: .y)) ?? 0.92
        let rawDisplay = (try? c.decodeIfPresent(String.self, forKey: .display_id)) ?? Self.primaryDisplayID
        self.init(anchor: rawAnchor, x: rawX, y: rawY, display_id: rawDisplay)
    }

    func toDictionary() -> [String: Any] {
        [
            "anchor": anchor,
            "x": x,
            "y": y,
            "display_id": display_id,
        ]
    }
}

/// Pure, unit-testable display geometry snapshot mirroring `NSScreen`.
struct SurfaceDisplayMetrics: Equatable, Sendable {
    let id: String
    let frame: CGRect
    let visibleFrame: CGRect

    static func currentDisplays() -> [SurfaceDisplayMetrics] {
        NSScreen.screens.enumerated().map { idx, screen in
            SurfaceDisplayMetrics(
                id: displayID(for: screen, fallbackIndex: idx),
                frame: screen.frame,
                visibleFrame: screen.visibleFrame
            )
        }
    }

    static func displayID(for screen: NSScreen, fallbackIndex: Int = 0) -> String {
        if let num = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber {
            return String(num.uint32Value)
        }
        return fallbackIndex == 0 ? SurfacePlacement.primaryDisplayID : "display-\(fallbackIndex)"
    }
}

/// Pure geometry math for drag-to-tear-off, multi-display persistence, monitor-unplug
/// safety clamping, and snap-to-redock near the menu-bar `X` button.
enum SurfacePlacementMath {
    static let edgeMargin: CGFloat = 12
    static let tearOffDistanceThreshold: CGFloat = 22
    static let redockSnapRadius: CGFloat = 42
    static let redockTopBandHeight: CGFloat = 18
    static let redockHorizontalTolerance: CGFloat = 110

    /// True once a header drag exceeds the tear-off threshold so casual clicks never detach.
    static func shouldTearOff(dragDistance: CGFloat, threshold: CGFloat = tearOffDistanceThreshold) -> Bool {
        dragDistance >= threshold
    }

    /// True when a floating panel has been dragged back near the menu-bar `X` icon or top dock zone.
    static func shouldSnapToRedock(
        panelFrame: CGRect,
        buttonFrame: CGRect?,
        visibleFrame: CGRect,
        radius: CGFloat = redockSnapRadius
    ) -> Bool {
        if let btn = buttonFrame {
            let dist = hypot(panelFrame.midX - btn.midX, panelFrame.maxY - btn.minY)
            if dist <= radius { return true }
            let nearTop = abs(panelFrame.maxY - min(btn.minY, visibleFrame.maxY)) <= redockTopBandHeight
            let nearX = abs(panelFrame.midX - btn.midX) <= redockHorizontalTolerance
            if nearTop && nearX { return true }
        }
        return false
    }

    /// Resolves a floating `SurfacePlacement` into a strictly visible screen-space rect.
    /// If `placement.display_id` is no longer attached (external monitor unplugged), falls
    /// back cleanly to `primaryDisplayID` (or the first available display) and clamps inside `visibleFrame`.
    static func resolvedFloatingFrame(
        placement: SurfacePlacement,
        bubbleSize: CGSize,
        displays: [SurfaceDisplayMetrics],
        primaryDisplayID: String? = nil,
        margin: CGFloat = edgeMargin
    ) -> (frame: CGRect, displayID: String) {
        let fallbackDisplay = SurfaceDisplayMetrics(
            id: SurfacePlacement.primaryDisplayID,
            frame: CGRect(x: 0, y: 0, width: 1440, height: 900),
            visibleFrame: CGRect(x: 0, y: 40, width: 1440, height: 835)
        )
        let target: SurfaceDisplayMetrics = {
            if let matched = displays.first(where: { $0.id == placement.display_id }) {
                return matched
            }
            if let primaryDisplayID, let primary = displays.first(where: { $0.id == primaryDisplayID }) {
                return primary
            }
            return displays.first ?? fallbackDisplay
        }()

        let visible = target.visibleFrame
        let clampedW = min(bubbleSize.width, visible.width)
        let clampedH = min(bubbleSize.height, visible.height)
        let effMarginX = visible.width >= clampedW + margin * 2 ? margin : 0
        let effMarginY = visible.height >= clampedH + margin * 2 ? margin : 0
        let availW = max(0, visible.width - clampedW - effMarginX * 2)
        let availH = max(0, visible.height - clampedH - effMarginY * 2)

        let nx = CGFloat(min(1.0, max(0.0, placement.x)))
        let ny = CGFloat(min(1.0, max(0.0, placement.y)))
        let originX = (visible.minX + effMarginX + nx * availW).rounded()
        let originY = (visible.minY + effMarginY + ny * availH).rounded()
        let raw = CGRect(x: originX, y: originY, width: clampedW, height: clampedH)
        let safe = CommandBox.clamped(raw, to: visible)
        return (safe, target.id)
    }

    /// Converts a screen-space panel frame back into display-relative normalized `SurfacePlacement`.
    static func captureFloatingPlacement(
        frame: CGRect,
        displays: [SurfaceDisplayMetrics],
        margin: CGFloat = edgeMargin
    ) -> SurfacePlacement {
        let center = CGPoint(x: frame.midX, y: frame.midY)
        let matched = displays.first {
            $0.frame.minX <= center.x && center.x <= $0.frame.maxX
                && $0.frame.minY <= center.y && center.y <= $0.frame.maxY
        } ?? displays.first

        guard let display = matched else {
            return SurfacePlacement(anchor: SurfacePlacement.anchorFloating, x: 0.5, y: 0.85, display_id: SurfacePlacement.primaryDisplayID)
        }
        let visible = display.visibleFrame
        let clamped = CommandBox.clamped(frame, to: visible)
        let effMarginX = visible.width >= clamped.width + margin * 2 ? margin : 0
        let effMarginY = visible.height >= clamped.height + margin * 2 ? margin : 0
        let availW = max(1, visible.width - clamped.width - effMarginX * 2)
        let availH = max(1, visible.height - clamped.height - effMarginY * 2)

        let nx = Double(min(1.0, max(0.0, (clamped.minX - (visible.minX + effMarginX)) / availW)))
        let ny = Double(min(1.0, max(0.0, (clamped.minY - (visible.minY + effMarginY)) / availH)))
        return SurfacePlacement(
            anchor: SurfacePlacement.anchorFloating,
            x: (nx * 10000).rounded() / 10000,
            y: (ny * 10000).rounded() / 10000,
            display_id: display.id
        )
    }
}

/// Thin JSON persistence store for `SurfacePlacement` (`~/.xdive/surface-placement.json`)
/// with optional non-blocking control-socket mirroring (`surface_placement_set`).
final class SurfacePlacementStore: ObservableObject {
    typealias ControlTransport = @Sendable ([String: Any]) async throws -> [String: Any]

    @Published private(set) var placement: SurfacePlacement

    let fileURL: URL
    private let transport: ControlTransport?

    static var defaultFileURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".xdive/surface-placement.json")
    }

    init(
        fileURL: URL = SurfacePlacementStore.defaultFileURL,
        transport: ControlTransport? = nil
    ) {
        self.fileURL = fileURL
        self.transport = transport
        self.placement = Self.load(from: fileURL) ?? .dockedDefault
    }

    func update(_ next: SurfacePlacement, syncToBackend: Bool = true) {
        placement = next
        saveToDisk(next)
        if syncToBackend, let transport {
            var payload = next.toDictionary()
            payload["op"] = "surface_placement_set"
            Task {
                _ = try? await transport(payload)
            }
        }
    }

    func dock() {
        var next = placement
        next.anchor = SurfacePlacement.anchorMenuBar
        update(next)
    }

    func undock(at frame: CGRect, displays: [SurfaceDisplayMetrics] = SurfaceDisplayMetrics.currentDisplays()) {
        let captured = SurfacePlacementMath.captureFloatingPlacement(frame: frame, displays: displays)
        update(captured)
    }

    private func saveToDisk(_ value: SurfacePlacement) {
        let dir = fileURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? encoder.encode(value) {
            try? data.write(to: fileURL, options: .atomic)
        }
    }

    static func load(from url: URL) -> SurfacePlacement? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(SurfacePlacement.self, from: data)
    }
}
